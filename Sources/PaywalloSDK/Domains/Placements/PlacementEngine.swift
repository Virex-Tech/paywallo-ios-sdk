import Foundation

/// What the engine needs from the rest of the SDK.
struct PlacementDependencies {
    var api: ApiClient
    var storage: NativeStorage = .shared
    var contentDirectory: URL = PaywallContentStore.defaultDirectory
    var distinctId: () -> String
    var userProperties: () -> [String: AnyCodable] = { [:] }
    var email: () -> String? = { nil }
    var attribution: () -> AttributionCapture? = { nil }
    var deepLink: () -> DeferredDeepLink? = { nil }
    var updateProperties: ([String: AnyCodable]) async -> Void = { _ in }
    var track: (String, [String: AnyCodable], EventPriority) -> Void
    /// Product ids of the verified, active StoreKit transactions.
    var localProductIds: () async -> [String] = { [] }
    /// Cache-or-server status; `nil` when unknown (an error is never "inactive").
    var remoteSubscription: () async -> ConfirmedSubscription? = { nil }
    /// Asks the server once per launch, whatever the cache says.
    var confirmSubscription: () async -> Void = {}
    /// Last status on disk, for `device.subscriptionState` when the server is mute.
    var savedSubscription: () async -> ConfirmedSubscription? = { nil }
    /// Alpha-2; `nil` when the store does not say.
    var storefrontCountry: () async -> String? = { nil }
    var purchaseCompleted: () async -> Void = {}
    var firstSeen: () async -> Date? = { nil }
    /// `false` when the SDK left any mark of earlier use on this device.
    var isNewInstall: () -> Bool = { false }
    var testMode = TestMode()
    var now: () -> Double = { Date().timeIntervalSince1970 * 1000 }
}

struct PlacementRuntime {
    let dependencies: PlacementDependencies
    let config: PlacementConfigClient
    let store: PlacementStore
    let content: PaywallContentStore
}

struct PlacementCall {
    let placement: String
    var params: [String: JSONValue] = [:]
    var handler: PlacementHandler?
    var feature: (() -> Void)?
}

/// The app decides on the device (CONTRATO §4).
@MainActor
final class PlacementEngine {
    typealias Continuation = @MainActor () async -> Void

    /// Of the store and of the server, asked together.
    private static let subscriptionTimeoutMs = 2000
    private static let assignmentsPath = "/sdk/v2/paywall-assignments"
    private static let maxAssignmentBatch = 50
    /// Of someone opening the app.
    private static let openingPlacements: Set<String> = ["app_install", "app_launch", "session_start"]

    private let readyTimeoutMs: Int
    private let loadTimeoutMs: Int
    /// Automatic placements waiting for the first config, outside the decision queue.
    private var deferred: Task<Task<Void, Never>, Never>?
    /// `dismiss()` calls, to cancel a paywall still being decided.
    private(set) var dismissals = 0
    /// From the preview link until it leaves the screen: no automatic paywall meanwhile.
    var isPreviewActive = false
    private(set) var runtime: PlacementRuntime?
    private var presenter: PlacementPresenting?
    private var session: PaywallSession?
    private var busy = false
    private var initialRefresh: Task<Void, Never>?
    private var isStarted = false
    /// The app was on screen at least once: a silent push, a background task or prewarming starts
    /// the process without it.
    private var wasActive = false
    /// Opening placements waiting for that.
    private var held: [String] = []
    /// When a `session_start` that waited went out: the session may announce the same opening again.
    private var sessionReleasedAt: Date?
    private var startWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Tail of the serial queue of decisions.
    private var queue: Task<Void, Never>?

    nonisolated init(readyTimeoutMs: Int = 5000, loadTimeoutMs: Int = 10_000) {
        self.readyTimeoutMs = readyTimeoutMs
        self.loadTimeoutMs = loadTimeoutMs
    }

    // MARK: - Lifecycle

    /// Called by the SDK init. Never throws nor blocks it.
    func start(_ dependencies: PlacementDependencies, presenter: PlacementPresenting?, isActive: Bool = true) {
        guard runtime == nil else { return }
        if isActive { wasActive = true }
        let runtime = PlacementRuntime(
            dependencies: dependencies,
            config: PlacementConfigClient(api: dependencies.api, storage: dependencies.storage),
            store: PlacementStore(storage: dependencies.storage),
            content: PaywallContentStore(directory: dependencies.contentDirectory)
        )
        self.runtime = runtime
        self.presenter = presenter
        readStorefront(dependencies)
        Task { await self.boot(runtime) }
    }

    /// Nobody waits for the store: the answer goes to disk and holds from the next decision on.
    private func readStorefront(_ dependencies: PlacementDependencies) {
        Task {
            guard let country = await dependencies.storefrontCountry() else { return }
            dependencies.storage.set(PaywalloConstants.storefrontCountryKey, value: country)
        }
    }

    private func boot(_ runtime: PlacementRuntime) async {
        let firstSeen = await runtime.dependencies.firstSeen()
        guard self.runtime?.store === runtime.store else { return }
        runtime.store.load(firstSeen: firstSeen, isNewInstall: runtime.dependencies.isNewInstall())
        runtime.config.load()
        let refresh = Task { _ = await runtime.config.refresh() }
        initialRefresh = refresh
        confirmSubscription(runtime, after: refresh)

        // Automatic placements go to the queue before any app `register` waiting on us.
        if runtime.store.isFirstLaunch { enqueueAutomatic("app_install") }
        enqueueAutomatic("app_launch")
        for trigger in pendingAutomatic { enqueueAutomatic(trigger.placement, params: trigger.params) }
        pendingAutomatic = []
        isStarted = true
        startWaiters.values.forEach { $0.resume(returning: true) }
        startWaiters = [:]

        let unsynced = runtime.store.state.assignments.values.filter { !$0.synced }
        if !unsynced.isEmpty {
            Task { await self.syncAssignments(runtime.dependencies.distinctId(), Array(unsynced)) }
        }
        await preload(nil)
    }

    /// The cached status does not know who became a tester. Only for who has campaigns, and no
    /// decision waits for it.
    private func confirmSubscription(_ runtime: PlacementRuntime, after refresh: Task<Void, Never>) {
        func hasCampaigns() -> Bool { runtime.config.document?.campaigns.isEmpty == false }
        Task {
            if !hasCampaigns() { await refresh.value }
            if hasCampaigns() { await runtime.dependencies.confirmSubscription() }
        }
    }

    private var pendingAutomatic: [(placement: String, params: [String: JSONValue])] = []

    /// The init wait counts from `since`, the arrival of the call, not from its turn.
    func waitForStart(since: Date = Date()) async -> Bool {
        if isStarted { return true }
        let remaining = readyTimeoutMs - Int(-since.timeIntervalSinceNow * 1000)
        guard remaining > 0 else { return false }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            startWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining) * 1_000_000)
                self?.startWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    /// fullReset(): back to the state before init.
    func stop() {
        presenter?.dismiss()
        startWaiters.values.forEach { $0.resume(returning: false) }
        startWaiters = [:]
        pendingAutomatic = []
        held = []
        sessionReleasedAt = nil
        wasActive = false
        runtime = nil
        presenter = nil
        session = nil
        busy = false
        isStarted = false
        queue = nil
        initialRefresh = nil
        deferred = nil
        isPreviewActive = false
    }

    /// reset()/deleteUserData().
    func clear() async {
        // The survey on screen belongs to the user who is leaving.
        presenter?.dropSurvey()
        // Before boot loads state and cache, triggers wait for it.
        guard isStarted else {
            NativeStorage.shared.remove(PlacementStore.storageKey)
            return
        }
        guard await waitForStart() else { return }
        runtime?.store.clear()
    }

    /// The app is on screen and takes touches.
    func becameActive() {
        guard !wasActive else { return }
        wasActive = true
        held.forEach { enqueueAutomatic($0) }
        if held.contains("session_start") { sessionReleasedAt = Date() }
        held = []
    }

    /// The app came back to the foreground.
    func foreground() {
        guard let runtime, isStarted else { return }
        readStorefront(runtime.dependencies)
        Task {
            if await runtime.config.refreshIfStale() { await self.preload(nil) }
        }
    }

    // MARK: - Public operations

    func register(_ call: PlacementCall) -> Task<Void, Never> {
        guard PlacementName.isValid(call.placement) else {
            call.handler?.onError?(PlacementError(code: PlacementErrorCode.invalidPlacement))
            return Task {}
        }
        return enqueue(call, automatic: false)
    }

    /// Fires one of the automatic placements.
    @discardableResult
    func fire(_ placement: String, params: [String: JSONValue] = [:]) -> Task<Void, Never> {
        guard runtime != nil else {
            // An init retry must not queue the same trigger twice.
            if !pendingAutomatic.contains(where: { $0.placement == placement }) {
                pendingAutomatic.append((placement, params))
            }
            return Task {}
        }
        return enqueueAutomatic(placement, params: params)
    }

    @discardableResult
    private func enqueueAutomatic(_ placement: String, params: [String: JSONValue] = [:]) -> Task<Void, Never> {
        if !wasActive, Self.openingPlacements.contains(placement) {
            if !held.contains(placement) { held.append(placement) }
            return Task {}
        }
        if placement == "app_install" { runtime?.store.installShown() }
        if placement == "session_start", let releasedAt = sessionReleasedAt {
            sessionReleasedAt = nil
            if Date().timeIntervalSince(releasedAt) < 10 { return Task {} }
        }
        let call = PlacementCall(placement: placement, params: params)
        // With a cached config it decides right away; without one it waits for the network
        // aside, so it does not hold the app's own calls.
        guard let runtime, runtime.config.document == nil, let refresh = initialRefresh else {
            return enqueue(call, automatic: true)
        }
        let previous = deferred
        let turn = Task { () -> Task<Void, Never> in
            _ = await previous?.value
            await refresh.value
            guard self.runtime?.store === runtime.store else { return Task {} }
            return self.enqueue(call, automatic: true)
        }
        deferred = turn
        return Task { await turn.value.value }
    }

    /// Same decision as `register`, without recording, assigning or presenting.
    func presentationResult(
        _ placement: String, params: [String: JSONValue]
    ) async -> PaywalloPresentationResult {
        func failed(_ code: String) -> PaywalloPresentationResult { .error(PlacementError(code: code)) }
        guard PlacementName.isValid(placement) else { return failed(PlacementErrorCode.invalidPlacement) }
        guard await waitForStart(), let runtime else { return failed(PlacementErrorCode.notReady) }
        guard let config = await runtime.config.current() else { return failed(PlacementErrorCode.configUnavailable) }
        let campaigns = config.campaigns(for: placement)
        if campaigns.isEmpty { return .skipped(.placementNotFound) }
        let snapshot = await takeSnapshot(config, placement: placement, params: params, needsSubscription: true)
        guard let match = PlacementDecision.match(campaigns, snapshot, runtime.store) else {
            return .skipped(.noAudienceMatch)
        }
        if match.variant.isHoldout {
            return .holdout(campaignId: match.campaign.id, audienceId: match.audience.id, variantId: match.variant.id)
        }
        return .paywall(
            paywallId: match.variant.paywallId ?? "",
            campaignId: match.campaign.id,
            audienceId: match.audience.id,
            variantId: match.variant.id
        )
    }

    /// Downloads content (and warms the renderer) only for what is reachable.
    func preload(_ names: [String]?) async {
        guard await waitForStart(), let runtime else { return }
        await initialRefresh?.value
        guard let config = runtime.config.document else { return }
        func wanted(_ name: String) -> Bool { names?.contains(name) ?? true }
        let campaigns = config.campaigns.filter { $0.placements?.contains(where: wanted) ?? false }
        if campaigns.isEmpty { return }
        let snapshot = await takeSnapshot(config, placement: "", params: [:], needsSubscription: true)
        var done: Set<String> = []
        for campaign in campaigns {
            let placement = campaign.placements?.first(where: wanted) ?? ""
            for match in PlacementDecision.preloadCandidates(campaign, snapshot, runtime.store) {
                guard let paywallId = match.variant.paywallId, done.insert(paywallId).inserted,
                      let request = await buildRequest(snapshot, match, placement: placement) else { continue }
                await presenter?.preload(request)
            }
        }
    }

    func dismiss() {
        dismissals += 1
        session?.cancel()
        presenter?.dismiss()
    }

    // MARK: - Preview

    /// A paywall is loading or open, the preview included.
    var isPaywallOpen: Bool { busy || (presenter?.isPresenting ?? false) }

    /// Variables of the paywall for the preview: only reads, and skips the subscription lookup.
    func previewContext() async -> JSONValue {
        let config = PlacementConfigDocument(schemaVersion: 1, campaigns: [], paywalls: nil, products: nil)
        let snapshot = await takeSnapshot(config, placement: "preview", params: [:], needsSubscription: false)
        return .object([
            "user": .object(snapshot.context.user),
            "device": .object(snapshot.context.device),
            "params": .object([:]),
        ])
    }

    /// On a cold start the link may arrive before the app has a window.
    func waitForPresenter() async -> Bool {
        for _ in 0..<(readyTimeoutMs / 50) where presenter?.isAvailable != true {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return presenter?.isAvailable == true
    }

    /// Nothing of the app is told nor recorded.
    func presentPreview(_ request: PresentRequest) async -> CloseOutcome {
        guard let presenter else { return .loadFailed }
        return await presenter.present(request, events: PresentEvents(
            onVisible: {}, onCustomAction: { _ in }, onCustomPlacement: { _, _ in },
            onUserAttributes: { _ in }, onPurchaseProblem: { _, _ in }
        ))
    }

    // MARK: - Decision

    /// Decisions run one at a time, in arrival order; presentation does not hold the queue.
    private func enqueue(_ call: PlacementCall, automatic: Bool) -> Task<Void, Never> {
        let previous = queue
        let arrival = Date()
        let turn = Task { () -> Continuation in
            await previous?.value
            return await self.decide(call, automatic: automatic, arrival: arrival)
        }
        queue = Task { _ = await turn.value }
        return Task {
            let next = await turn.value
            await next()
        }
    }

    private func decide(_ call: PlacementCall, automatic: Bool, arrival: Date) async -> Continuation {
        func error(_ code: String) -> Continuation {
            { call.handler?.onError?(PlacementError(code: code)) }
        }
        // Automatic ones are queued by `boot` itself.
        if !automatic, !(await waitForStart(since: arrival)) { return error(PlacementErrorCode.notReady) }
        guard let runtime else { return error(PlacementErrorCode.notReady) }
        let placement = call.placement
        let generation = runtime.store.generation
        let dismissed = dismissals
        if !automatic, presenter?.isAvailable != true {
            return error(PlacementErrorCode.noPresenter)
        }
        guard let config = automatic ? runtime.config.document : await runtime.config.current() else {
            if automatic, generation == runtime.store.generation {
                runtime.store.recordOccurrence(placement, at: runtime.dependencies.now())
            }
            return error(PlacementErrorCode.configUnavailable)
        }
        let campaigns = config.campaigns(for: placement)
        let snapshot = await takeSnapshot(
            config, placement: placement, params: call.params, needsSubscription: !campaigns.isEmpty
        )
        let current = generation == runtime.store.generation
        if current { runtime.store.recordOccurrence(placement, at: snapshot.context.now) }
        if campaigns.isEmpty { return skip(call, .placementNotFound) }
        guard let presenter, presenter.isAvailable else { return error(PlacementErrorCode.noPresenter) }
        // In front of a preview there is no user action to lose.
        if automatic, isPreviewActive { return {} }
        // The preview does not refuse the app's `register`: it leaves when that paywall opens.
        if busy || (presenter.isPresenting && !presenter.isPreviewing) {
            trackTrigger(placement, result: "error", reason: PlacementErrorCode.alreadyPresented)
            return error(PlacementErrorCode.alreadyPresented)
        }
        guard let match = PlacementDecision.match(campaigns, snapshot, runtime.store) else {
            trackTrigger(placement, result: "skipped", reason: "no_audience_match")
            return skip(call, .noAudienceMatch)
        }
        if current { recordAssignment(snapshot.distinctId, match) }
        trackTrigger(placement, result: match.variant.isHoldout ? "holdout" : "paywall", match: match)
        if match.variant.isHoldout {
            if current { runtime.store.recordHit(match.audience.id, at: runtime.dependencies.now()) }
            return skip(call, .holdout)
        }
        busy = true
        let session = PaywallSession(
            engine: self, runtime: runtime, presenter: presenter, snapshot: snapshot, match: match, call: call
        )
        self.session = session
        if dismissed != dismissals { session.cancel() }
        return { await self.present(session) }
    }

    private func present(_ session: PaywallSession) async {
        let conclude = await session.run()
        // Released before the feature: it may call another register.
        if self.session === session {
            self.session = nil
            busy = false
        }
        await conclude()
    }

    private func skip(_ call: PlacementCall, _ reason: PlacementSkipReason) -> Continuation {
        {
            call.handler?.onSkip?(reason)
            call.feature?()
        }
    }

    // MARK: - Snapshot and request

    func subscription(_ config: PlacementConfigDocument) async -> SubscriptionSnapshot {
        guard let dependencies = runtime?.dependencies else { return SubscriptionSnapshot() }
        let local = DeadlineBox<[String]>()
        let remote = DeadlineBox<ConfirmedSubscription>()
        let saved = DeadlineBox<ConfirmedSubscription>()
        await withDeadline(timeoutMs: Self.subscriptionTimeoutMs) {
            let store = Task { local.value = await dependencies.localProductIds() }
            let disk = Task { saved.value = await dependencies.savedSubscription() }
            remote.value = await dependencies.remoteSubscription()
            await disk.value
            await store.value
        }
        let answer = remote.value
        let simulated = dependencies.testMode.purchases
        let localIds = simulated.isEmpty ? local.value : (local.value ?? []) + simulated.map { $0.productId }
        var snapshot = SubscriptionSnapshot.resolve(
            localProductIds: localIds, remote: answer?.status, products: config.products ?? [:],
            confirmedAt: answer?.confirmedAt
        )
        snapshot.state = (answer ?? saved.value)?.state(isSubscriber: snapshot.status == .active, now: Date())
        if let last = simulated.last, snapshot.state != "trial", snapshot.state != "active" {
            snapshot.state = last.isTrial ? "trial" : "active"
        }
        return snapshot
    }

    /// The store's side of `subscription(_:)` alone, for who already heard "no" from the server.
    func isSubscriberInStore(_ localPurchases: @escaping @Sendable () async -> [StorePurchase]) async -> Bool {
        let local = DeadlineBox<[StorePurchase]>()
        await withDeadline(timeoutMs: Self.subscriptionTimeoutMs) { local.value = await localPurchases() }
        let products = runtime?.config.document?.products ?? [:]
        return (local.value ?? []).contains { SubscriptionSnapshot.grantsAccess($0, products: products) }
    }

    /// Identity, attributes and occurrences frozen until the end of the call.
    func takeSnapshot(
        _ config: PlacementConfigDocument,
        placement: String,
        params: [String: JSONValue],
        needsSubscription: Bool
    ) async -> PlacementSnapshot {
        guard let runtime else {
            return PlacementSnapshot(
                config: config, distinctId: "", subscription: SubscriptionSnapshot(), context: EvaluationContext(now: 0)
            )
        }
        let dependencies = runtime.dependencies
        let distinctId = dependencies.distinctId()
        // Captured before the await: the current call does not count itself.
        let generation = runtime.store.generation
        let state = runtime.store.state
        let subscription = needsSubscription ? await self.subscription(config) : SubscriptionSnapshot()
        let now = dependencies.now()
        let device = PlacementAttributes.device(.init(
            state: state,
            isFirstLaunch: runtime.store.isFirstLaunch,
            isSandbox: dependencies.api.getEnvironment() == .sandbox,
            subscription: subscription,
            storage: dependencies.storage,
            now: now
        ))
        let user = PlacementAttributes.user(
            distinctId: distinctId,
            properties: dependencies.userProperties(),
            email: dependencies.email(),
            attribution: dependencies.attribution(),
            deepLink: dependencies.deepLink()
        )
        let context = EvaluationContext(
            user: user,
            device: device,
            params: params,
            event: ["name": .string(placement)],
            occurrences: state.occurrences,
            now: now
        )
        return PlacementSnapshot(
            generation: generation,
            config: config,
            distinctId: distinctId,
            subscription: subscription,
            context: context,
            isTest: dependencies.testMode.isActive
        )
    }

    /// `nil` when the paywall or its content is unavailable (`load_failed`).
    func buildRequest(_ snapshot: PlacementSnapshot, _ match: PlacementMatch, placement: String) async -> PresentRequest? {
        guard let runtime, let paywallId = match.variant.paywallId,
              let paywall = snapshot.config.paywall(paywallId) else { return nil }
        let deadline = Date().addingTimeInterval(Double(loadTimeoutMs) / 1000)
        let content = DeadlineBox<String>()
        let store = runtime.content
        let api = runtime.dependencies.api
        let versionId = paywall.versionId
        await withDeadline(timeoutMs: loadTimeoutMs) {
            content.value = await store.load(api: api, versionId: versionId)
        }
        guard let craftData = content.value else { return nil }
        let slots = paywall.productSlots ?? []
        var seen: Set<String> = []
        let products = slots.compactMap { slot -> (id: String, product: ConfigProduct)? in
            guard seen.insert(slot.productId).inserted, let product = snapshot.config.products?[slot.productId]
            else { return nil }
            return (slot.productId, product)
        }
        return PresentRequest(
            paywallId: paywallId,
            versionId: paywall.versionId,
            craftData: craftData,
            settings: paywall.settings ?? .object([:]),
            productSlots: slots,
            products: products,
            context: .object([
                "user": .object(snapshot.context.user),
                "device": .object(snapshot.context.device),
                "params": .object(snapshot.context.params),
            ]),
            tracking: PresentRequest.Tracking(
                placement: placement,
                campaignId: match.campaign.id,
                audienceId: match.audience.id,
                epoch: match.audience.epoch,
                variantId: match.variant.id
            ),
            deadline: deadline,
            surveys: Survey.parse(paywall.surveys),
            isTest: snapshot.isTest
        )
    }

    // MARK: - Tracking and assignments

    /// `$paywall_trigger`: only for a placement that exists in the config.
    func trackTrigger(_ placement: String, result: String, reason: String? = nil, match: PlacementMatch? = nil) {
        var properties: [String: AnyCodable] = [
            "placement": AnyCodable(placement),
            "result": AnyCodable(result),
        ]
        if let reason { properties["reason"] = AnyCodable(reason) }
        if let match {
            properties["campaign_id"] = AnyCodable(match.campaign.id)
            properties["audience_id"] = AnyCodable(match.audience.id)
            properties["epoch"] = AnyCodable(match.audience.epoch)
            properties["variant_id"] = AnyCodable(match.variant.id)
        }
        guard let dependencies = runtime?.dependencies else { return }
        if dependencies.testMode.isActive { properties = TestMode.mark(properties) }
        dependencies.track("$paywall_trigger", properties, .normal)
    }

    /// Stores the sticky assignment and tries to sync when it changed.
    func recordAssignment(_ distinctId: String, _ match: PlacementMatch) {
        guard let runtime else { return }
        let current = runtime.store.state.assignments[match.audience.id]
        if current?.epoch == match.audience.epoch, current?.variantId == match.variant.id { return }
        let assignment = StoredAssignment(
            audienceId: match.audience.id,
            epoch: match.audience.epoch,
            variantId: match.variant.id,
            assignedAt: ISO8601DateFormatter().string(from: Date()),
            synced: false
        )
        runtime.store.setAssignment(assignment)
        Task { await self.syncAssignments(distinctId, [assignment]) }
    }

    /// One attempt, no queue: what fails stays `synced: false` and goes out on the next init.
    /// The answer applies to the next presentation.
    private func syncAssignments(_ distinctId: String, _ pending: [StoredAssignment]) async {
        guard let runtime, !distinctId.isEmpty, !pending.isEmpty else { return }
        struct Response: Decodable {
            struct Item: Decodable {
                let audienceId: String
                let epoch: Int
                let variantId: String
            }
            let assignments: [Item]?
        }
        let batch = Array(pending.prefix(Self.maxAssignmentBatch))
        let body: [String: Any] = [
            "distinctId": distinctId,
            "assignments": batch.map {
                ["audienceId": $0.audienceId, "epoch": $0.epoch, "variantId": $0.variantId, "assignedAt": $0.assignedAt]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let response = try? await runtime.dependencies.api.post(
                path: Self.assignmentsPath, body: data, skipRetry: true
              ),
              response.ok else { return }
        let stored = (try? JSONDecoder().decode(Response.self, from: response.data))?.assignments ?? []
        for sent in batch {
            // A reset() during the request erased the record: do not bring it back.
            guard var current = runtime.store.state.assignments[sent.audienceId],
                  current.epoch == sent.epoch, current.assignedAt == sent.assignedAt else { continue }
            if let kept = stored.first(where: { $0.audienceId == sent.audienceId && $0.epoch == sent.epoch }) {
                current.variantId = kept.variantId
            }
            current.synced = true
            runtime.store.setAssignment(current)
        }
    }
}
