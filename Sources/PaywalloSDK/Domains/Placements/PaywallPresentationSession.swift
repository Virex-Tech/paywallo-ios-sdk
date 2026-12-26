import Foundation

/// The view behind one presentation.
@MainActor
protocol PaywallSurface: AnyObject {
    func inject(_ script: String)
    /// The paywall rendered: show it.
    func reveal()
    /// The web renderer died: load the page again.
    func reload()
    func notify(_ message: String)
    /// Covers the paywall until `answerSurvey` or `dismissSurvey`.
    func showSurvey(_ survey: Survey, labels: SurveyLabels)
    /// Stays over the paywall while it is open.
    func showTestBanner(_ text: String)
    /// The SDK's own sheet, in place of the store's. Answers `cancel` if the paywall leaves first.
    func askTestPurchase(_ labels: TestModeLabels, hasTrial: Bool) async -> TestPurchaseChoice
    func dismiss() async
}

enum PaywallPurchaseStatus: String, Equatable {
    case purchased, cancelled, pending, failed
    /// Who already had the product got it back: access, but no sale of this paywall.
    case restored
    /// The store sold it but StoreKit could not verify the transaction.
    case unconfirmed

    init(_ result: PurchaseResult) {
        if result.success {
            self = result.restored ? .restored : .purchased
        } else if result.pending {
            self = .pending
        } else if result.error?.userCancelled == true {
            self = .cancelled
        } else {
            self = result.error?.code == PurchaseErrorCode.validationFailed ? .unconfirmed : .failed
        }
    }
}

/// What one presentation needs from the SDK and the system.
struct PresentationDependencies {
    /// Who uses the app now.
    var distinctId: () -> String = { "" }
    var loadStoreProducts: ([String]) async -> [StoreProductInfo]
    var purchase: (
        _ storeProductId: String, _ paywallId: String, _ variantId: String, _ buyer: String
    ) async -> PaywallPurchaseStatus
    /// Takes the store ids this paywall sells.
    var restore: (Set<String>) async -> Bool
    /// The paywall closed while the purchase was still running.
    var abandonPurchase: () -> Void = {}
    /// The paywall was still there to take the paid product. Otherwise the next tap gets it.
    var purchaseReceived: (_ storeProductId: String, _ buyer: String?) -> Void = { _, _ in }
    /// Calls back with the store product id and the buyer of a pending purchase that got approved.
    var onPurchaseApproved: (@escaping (_ storeProductId: String, _ buyer: String?) -> Void) -> () -> Void
    var track: (String, [String: AnyCodable]) -> Void
    var openURL: @MainActor (_ url: String, _ inApp: Bool) -> Void = { _, _ in }
    var haptic: @MainActor (String) -> Void = { _ in }
    var requestReview: @MainActor () -> Void = {}
    var requestPermission: (String) async -> String = { _ in "unsupported" }
    var language: () -> (current: String, fallback: String)
    var loadTimeoutMs = 10_000
    /// Longest a close waits for a running purchase or restore.
    var closeTimeoutMs = 15_000
    /// Longest the page waits for the app's `onCustomCallback`.
    var callbackTimeoutMs = 10_000
    /// The preview opens without prices when the store takes longer.
    var previewPricesMs = 5_000
    var testMode = TestMode()
    /// The free trial just started with this store product; `nil` when there is none.
    var startedTrial: (_ storeProductId: String) async -> StartedTrial? = { _ in nil }
    var trialReminders = TrialReminders()
}

/// One presentation, from `present` to its result. No UIKit here, so it is testable.
@MainActor
final class PaywallPresentationSession {
    private static let loadFailed = CloseOutcome.loadFailed

    /// One product tried on this paywall: any of them may be approved later.
    private final class Attempt {
        let productId: String
        let closeOnSuccess: Bool
        /// Who tapped it here: the id may change with the paywall open. The approval of a purchase
        /// anyone else left pending is not of this paywall.
        let buyers: Set<String>
        let reminder: TrialReminder?
        /// Already settled as paid: what the store answers later does not count.
        var approved = false

        init(productId: String, closeOnSuccess: Bool, buyers: Set<String>, reminder: TrialReminder? = nil) {
            self.productId = productId
            self.closeOnSuccess = closeOnSuccess
            self.buyers = buyers
            self.reminder = reminder
        }
    }

    private let request: PresentRequest
    private let events: PresentEvents
    private var dependencies: PresentationDependencies
    /// The real one: a purchase left pending before the test mode may still be approved.
    private let takeReceipt: (_ storeProductId: String, _ buyer: String?) -> Void
    private var isTest = false
    private weak var surface: PaywallSurface?

    private var outcome: CloseOutcome?
    private var continuation: CheckedContinuation<CloseOutcome, Never>?
    private var products: Task<PaywallProducts, Never>?
    private var storeIds: [String: String] = [:]
    private var trialIds: Set<String> = []
    private var dataRequested = false
    private var dataSent = false
    private var storeBusy = false
    private var isPurchasing = false
    private var closeTimer: Task<Void, Never>?
    /// A close asked for while a purchase or restore was running.
    private var deferred: CloseOutcome?
    private var reloaded = false
    private var visibleAt: Date?
    private var seenIds: Set<String> = []
    private var loadTimer: Task<Void, Never>?
    /// Changes on reload: an answer meant for the previous page is dropped.
    private var pageNumber = 0
    /// The page announces itself while mounting: it only counts if the paywall appears.
    private var heldPageViews: [[String: AnyCodable]] = []

    /// By store product id.
    private var attempts: [String: Attempt] = [:]
    private var lastAttempt = 0
    private var stopWatching: (() -> Void)?
    /// Paid and the paywall stayed open: from here on every close is `purchased`.
    private var paid = false
    /// The store never said whether it charged.
    private var unconfirmed = false
    /// Approvals that arrived while the store was busy with another request.
    private var lateApprovals: [String] = []
    /// Of a purchase already confirmed: scheduled once the paywall is gone.
    /// shortcut: lost if the app dies with the paywall open; keep it on disk if that shows up.
    private var reminder: (text: TrialReminder, storeId: String, buyer: String)?

    /// On screen, with the result already decided.
    private(set) var survey: Survey?
    /// The paywall is leaving the screen.
    private(set) var left = false

    var isBusy: Bool { storeBusy || survey != nil }
    var isPreview: Bool { request.isPreview }

    init(
        request: PresentRequest,
        events: PresentEvents,
        surface: PaywallSurface,
        dependencies: PresentationDependencies
    ) {
        self.request = request
        self.events = events
        self.surface = surface
        self.dependencies = dependencies
        self.takeReceipt = dependencies.purchaseReceived
    }

    /// There is no way back until the paywall closes: a `reset()`, another user or the end of the
    /// mode must not turn the next tap into a real charge.
    private func enterTestMode() {
        isTest = true
        let consumables = request.products.filter { $0.product.type == "consumable" }
        dependencies = dependencies.simulated(
            consumables: Set(consumables.compactMap { $0.product.appleProductId }),
            ask: { [weak self] storeId in await self?.askTestPurchase(storeId) ?? .cancel }
        )
        surface?.showTestBanner(TestModeLabels(language: dependencies.language().current).banner)
        events.onTestMode()
    }

    /// The server may say who is a tester only after the paywall opened.
    private func checkTestMode() {
        if !isTest, dependencies.testMode.isActive { enterTestMode() }
    }

    private func askTestPurchase(_ storeId: String) async -> TestPurchaseChoice {
        guard let surface else { return .cancel }
        let labels = TestModeLabels(language: dependencies.language().current)
        return await surface.askTestPurchase(labels, hasTrial: trialIds.contains(storeId))
    }

    /// Resolves once the paywall left the screen.
    func run() async -> CloseOutcome {
        // Closed before it began: nothing to load nor to watch.
        if !left { start() }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            if self.left { self.deliver() }
        }
    }

    private func start() {
        if request.isTest { enterTestMode() }
        let entries = request.products
        let introOffer = request.settings["introOffer"]?.stringValue ?? "automatic"
        let load = dependencies.loadStoreProducts
        let pricesTimeout = request.isPreview ? dependencies.previewPricesMs : nil
        products = Task {
            let ids = Array(Set(PaywallProductsBuilder.storeIds(entries).values))
            var store: [StoreProductInfo] = []
            if !ids.isEmpty {
                store = await Self.loadStore(ids, timeoutMs: pricesTimeout, load)
            }
            return PaywallProductsBuilder.build(entries, store: store, introOffer: introOffer)
        }
        startLoadTimer()
        if let storeId = request.awaitedProductId {
            watchApproval(
                storeId, Attempt(productId: storeId, closeOnSuccess: true, buyers: [dependencies.distinctId()])
            )
        }
    }

    private static func loadStore(
        _ ids: [String], timeoutMs: Int?, _ load: @escaping ([String]) async -> [StoreProductInfo]
    ) async -> [StoreProductInfo] {
        guard let timeoutMs else { return await load(ids) }
        let box = DeadlineBox<[StoreProductInfo]>()
        await withDeadline(timeoutMs: timeoutMs) { box.value = await load(ids) }
        return box.value ?? []
    }

    func handle(_ raw: String) {
        guard outcome == nil, let message = BridgeMessageV2.parse(raw) else { return }
        if let id = message.id, !seenIds.insert(id).inserted { return }
        if request.isPreview, handleInPreview(message.body) { return }

        switch message.body {
        case .ready: ready()
        case .close: finish(.declined)
        case .purchase(let productId, let closeOnSuccess, let reminder):
            Task { await self.purchase(productId, closeOnSuccess: closeOnSuccess, reminder: reminder) }
        case .restore: Task { await self.restore() }
        case .openURL(let url, let inApp): dependencies.openURL(url, inApp)
        case .haptic(let style): dependencies.haptic(style)
        case .requestReview: dependencies.requestReview()
        case .requestPermission(let permission):
            Task {
                let status = await self.dependencies.requestPermission(permission)
                self.sendPermission(permission, status)
            }
        case .customAction(let name): events.onCustomAction(name)
        case .customPlacement(let name, let params): events.onCustomPlacement(name, params)
        case .setUserAttributes(let attributes): events.onUserAttributes(attributes)
        case .customCallback(let callbackId, let name, let variables):
            Task { await self.answerCallback(callbackId, name, variables) }
        case .formResponse(let formId, let answers):
            var properties = trackingProperties()
            properties["form_id"] = AnyCodable(formId)
            properties["answers"] = AnyCodable(JSONValue.object(answers).foundation)
            track("$paywall_form_response", properties)
        case .pageView(let pageId, let pageName, let index):
            var properties = trackingProperties()
            properties["pageId"] = AnyCodable(pageId)
            properties["pageName"] = AnyCodable(pageName)
            properties["index"] = AnyCodable(index)
            if visibleAt == nil {
                heldPageViews.append(properties)
            } else {
                track("$paywall_page_view", properties)
            }
        }
    }

    /// Nothing in the preview has an effect outside the screen. `true` when the message ends
    /// here; the store is blocked in `purchase` and `restore`.
    private func handleInPreview(_ body: BridgeMessageV2.Body) -> Bool {
        switch body {
        case .customAction, .customPlacement, .requestReview, .openURL:
            notify(.previewAction)
        case .requestPermission(let permission):
            sendPermission(permission, "unsupported")
            notify(.previewAction)
        case .customCallback(let callbackId, _, _):
            send("callbackResult", ["callbackId": .string(callbackId), "status": .string("unhandled")])
        case .formResponse, .setUserAttributes:
            break
        case .ready, .close, .restore, .purchase, .haptic, .pageView:
            return false
        }
        return true
    }

    /// A plain link of the page, which leaves the app.
    func openLink(_ url: URL) {
        guard outcome == nil else { return }
        if request.isPreview { return notify(.previewAction) }
        dependencies.openURL(url.absoluteString, false)
    }

    /// The renderer died: reload once, then `load_failed`.
    func crashed() {
        guard outcome == nil else { return }
        if reloaded { return finish(Self.loadFailed) }
        reloaded = true
        dataRequested = false
        dataSent = false
        seenIds = []
        heldPageViews = []
        pageNumber += 1
        // Without a new timer, a reload stuck on a visible paywall would stay blank.
        startLoadTimer()
        surface?.reload()
    }

    func loadError() {
        if visibleAt == nil || reloaded { finish(Self.loadFailed) }
    }

    // MARK: - Closing

    func finish(_ asked: CloseOutcome) {
        guard outcome == nil else {
            // The app closes it over the survey: the result already decided stands.
            if asked == .programmatic, survey != nil { leave() }
            return
        }
        // The charge may still go through: decide once the store answered.
        if storeBusy, asked != .purchased, asked != .restored {
            deferred = asked
            startCloseTimer()
            return
        }
        settle(asked)
    }

    /// Nobody stays stuck behind a store that does not answer. The sale, if it still comes,
    /// is recorded by `IAPService` with the paywall gone.
    private func startCloseTimer() {
        guard closeTimer == nil else { return }
        let timeout = dependencies.closeTimeoutMs
        closeTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000)
            guard !Task.isCancelled, let self, let deferred = self.deferred, self.outcome == nil else { return }
            if self.isPurchasing { self.dependencies.abandonPurchase() }
            self.settle(deferred)
        }
    }

    private func settle(_ asked: CloseOutcome) {
        let result = paid ? .purchased : asked
        let mayHavePaid = storeBusy || unconfirmed
        outcome = result
        loadTimer?.cancel()
        closeTimer?.cancel()
        events.onFinish(mayHavePaid)
        trackClose(result)
        // Result and events are out; the survey only delays leaving the screen.
        guard let surface, var drawn = drawSurvey(asked: asked, result: result, mayHavePaid: mayHavePaid) else {
            return leave()
        }
        drawn.options.shuffle()
        survey = drawn
        surface.showSurvey(drawn, labels: SurveyLabels(language: dependencies.language().current))
    }

    private func leave() {
        guard !left else { return }
        left = true
        survey = nil
        stopWatching?()
        stopWatching = nil
        deliver()
    }

    private func deliver() {
        guard let continuation, let outcome else { return }
        self.continuation = nil
        let surface = surface
        let reminder = reminder
        let dependencies = dependencies
        Task {
            await surface?.dismiss()
            continuation.resume(returning: outcome)
            guard let reminder, let trial = await dependencies.startedTrial(reminder.storeId) else { return }
            await dependencies.trialReminders.schedule(
                reminder.text, trial, userId: reminder.buyer,
                stillWanted: { dependencies.distinctId() == reminder.buyer }
            )
        }
    }

    // MARK: - Survey

    /// `close`: the user gave up. `purchase`: bought (a restore or a close by the app do not count).
    private func drawSurvey(asked: CloseOutcome, result: CloseOutcome, mayHavePaid: Bool) -> Survey? {
        guard visibleAt != nil else { return nil }
        let moment: Survey.Moment
        switch (result, asked) {
        // May have paid: do not ask why they gave up.
        case (.declined, .declined) where !mayHavePaid: moment = .close
        case (.purchased, .declined), (.purchased, .purchased), (.purchased, .restored): moment = .purchase
        default: return nil
        }
        return request.surveys.first { $0.showOn == moment }.flatMap { events.claimSurvey($0) ? $0 : nil }
    }

    func answerSurvey(_ optionId: String, customText: String = "") {
        guard let survey else { return }
        let isOther = optionId == Survey.other
        let text = isOther ? Survey.cleanCustomText(customText.utf16) : ""
        let known = isOther ? survey.allowOther && !text.isEmpty : survey.options.contains { $0.id == optionId }
        guard known else { return }
        if !events.surveyOwnerChanged() {
            var properties: [String: AnyCodable] = [
                "survey_id": AnyCodable(survey.id),
                "paywall_id": AnyCodable(request.paywallId),
                "option_id": AnyCodable(optionId),
                "show_on": AnyCodable(survey.showOn.rawValue),
                "campaign_id": AnyCodable(request.tracking.campaignId),
                "audience_id": AnyCodable(request.tracking.audienceId),
                "variant_id": AnyCodable(request.tracking.variantId),
            ]
            if isOther { properties["custom_text"] = AnyCodable(text) }
            track("$survey_response", properties)
        }
        leave()
    }

    /// Leaves without answering; nothing is sent.
    func dismissSurvey() {
        if survey?.showClose == true { leave() }
    }

    /// `reset()`: leaves even with `showClose: false`.
    func dropSurvey() {
        if survey != nil { leave() }
    }

    // MARK: - Loading

    /// `deadline` covers the first load only; a reload gets a whole new timer.
    private func startLoadTimer() {
        loadTimer?.cancel()
        var timeout = dependencies.loadTimeoutMs
        if !reloaded, let deadline = request.deadline {
            timeout = min(timeout, max(1, Int(deadline.timeIntervalSinceNow * 1000)))
        }
        loadTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.finish(.loadFailed)
        }
    }

    /// The first `ready` (mounted) asks for the data; the second (rendered) shows it. The
    /// renderer sends `ready` again after every data message, so data goes only once.
    private func ready() {
        if !dataRequested {
            dataRequested = true
            Task { await self.sendPaywallData() }
            return
        }
        // A `ready` before the data reached the page is not "rendered".
        guard dataSent else { return }
        loadTimer?.cancel()
        surface?.reveal()
        guard visibleAt == nil else { return }
        visibleAt = Date()
        var properties = trackingProperties()
        properties["type"] = AnyCodable("viewed")
        track("paywall", properties)
        heldPageViews.forEach { track("$paywall_page_view", $0) }
        heldPageViews = []
        events.onVisible()
    }

    private func sendPaywallData() async {
        guard let loaded = await products?.value, outcome == nil else { return }
        // Without a single store product the paywall would show no price.
        guard loaded.resolved || request.isPreview else { return finish(Self.loadFailed) }
        storeIds = loaded.storeIds
        trialIds = loaded.trialIds
        let language = dependencies.language()
        let slots = request.productSlots.map { slot -> JSONValue in
            var fields: [String: JSONValue] = ["slot": .string(slot.slot), "productId": .string(slot.productId)]
            if let isDefault = slot.isDefault { fields["isDefault"] = .bool(isDefault) }
            return .object(fields)
        }
        var context = request.context.objectValue ?? [:]
        context["capabilities"] = .array(BridgeMessageV2.capabilities.map { .string($0) })
        send("context", context)
        send("paywall", [
            "craftData": .string(request.craftData),
            "settings": request.settings,
            "productSlots": .array(slots),
            "products": .array(loaded.products),
            "hasIntroductoryOffer": .bool(loaded.hasIntroductoryOffer),
            "currentLanguage": .string(language.current),
            "defaultLanguage": .string(language.fallback),
        ])
        dataSent = true
    }

    // MARK: - Messages to the page

    private func send(_ type: String, _ data: [String: JSONValue]) {
        guard outcome == nil else { return }
        surface?.inject(BridgeMessageV2.script(type: type, data: .object(data)))
    }

    private func sendPermission(_ permission: String, _ status: String) {
        send("permissionResult", ["permission": .string(permission), "status": .string(status)])
    }

    private func notify(_ notice: PaywallNotice) {
        surface?.notify(notice.text(language: dependencies.language().current))
    }

    private func answerCallback(_ callbackId: String, _ name: String, _ variables: [String: JSONValue]) async {
        let page = pageNumber
        var result: [String: JSONValue] = ["callbackId": .string(callbackId), "status": .string("unhandled")]
        if let callback = events.onCustomCallback {
            let values = variables.mapValues { value -> Any in
                // NSNumber, so the app can read it `as? Int` or `as? Double`.
                if case .number(let number) = value { return NSNumber(value: number) }
                return value.foundation
            }
            let callbackRequest = PlacementCallbackRequest(name: name, variables: values)
            let reply = DeadlineBox<PlacementCallbackReply>()
            await withDeadline(timeoutMs: dependencies.callbackTimeoutMs) { @MainActor in
                reply.value = await callback(callbackRequest)
            }
            if let answer = reply.value {
                result["status"] = .string(answer.status.rawValue)
                let data = BridgeMessageV2.callbackValues(JSONValue(any: answer.data))
                if !data.isEmpty { result["data"] = .object(data) }
            } else {
                result["status"] = .string("timeout")
            }
        }
        if page == pageNumber { send("callbackResult", result) }
    }

    // MARK: - Store

    private func purchase(_ productId: String, closeOnSuccess: Bool, reminder: TrialReminder?) async {
        guard !isBusy, visibleAt != nil, outcome == nil else { return }
        if request.isPreview { return blockStore(productId) }
        checkTestMode()
        storeBusy = true
        isPurchasing = true
        lastAttempt += 1
        let number = lastAttempt
        events.onStoreStart()
        send("purchaseState", ["isPurchasing": .bool(true)])
        let storeId = storeIds[productId]
        let buyer = dependencies.distinctId()
        let earlier = storeId.flatMap { attempts[$0]?.buyers } ?? []
        let entry = Attempt(
            productId: productId, closeOnSuccess: closeOnSuccess, buyers: earlier.union([buyer]), reminder: reminder
        )
        var status = PaywallPurchaseStatus.failed
        if let storeId {
            // Before the store: the approval may arrive ahead of the answer.
            watchApproval(storeId, entry)
            status = await dependencies.purchase(storeId, request.paywallId, request.tracking.variantId, buyer)
        }
        storeBusy = false
        isPurchasing = false
        guard outcome == nil else { return }
        if entry.approved { return resumeClose() }
        if let storeId, status == .purchased || status == .restored { dependencies.purchaseReceived(storeId, buyer) }
        // Same as a restore: closes even with `closeOnSuccess: false`.
        if status == .restored { return finish(.restored) }
        if status == .purchased {
            // An approval of this same purchase does not count again.
            entry.approved = true
            if let storeId { keepReminder(entry, storeId, buyer) }
            if closeOnSuccess { return finish(.purchased) }
            stayOpen(productId)
            return resumeClose()
        }
        // A plain failure says nothing about an earlier unconfirmed one.
        if status != .failed { unconfirmed = status == .unconfirmed }
        if deferred == nil {
            switch status {
            case .failed, .unconfirmed:
                notify(.purchaseFailed)
                events.onPurchaseProblem("transaction_fail", storeId ?? productId)
            case .cancelled:
                events.onPurchaseProblem("transaction_abandon", storeId ?? productId)
            case .pending:
                notify(.purchasePending)
            case .purchased, .restored:
                break
            }
        }
        report(status, entry, number)
        resumeClose()
    }

    private func restore() async {
        guard !isBusy, visibleAt != nil, outcome == nil else { return }
        if request.isPreview {
            blockStore(nil)
            return send("restoreState", ["isRestoring": .bool(false)])
        }
        checkTestMode()
        storeBusy = true
        events.onStoreStart()
        send("restoreState", ["isRestoring": .bool(true)])
        let restored = await dependencies.restore(Set(storeIds.values))
        storeBusy = false
        guard outcome == nil else { return }
        if restored { return finish(.restored) }
        send("restoreState", ["isRestoring": .bool(false)])
        if deferred == nil { notify(.restoreEmpty) }
        resumeClose()
    }

    private func blockStore(_ productId: String?) {
        notify(.previewPurchase)
        var state: [String: JSONValue] = ["isPurchasing": .bool(false), "outcome": .string("cancelled")]
        if let productId { state["productId"] = .string(productId) }
        send("purchaseState", state)
    }

    private func watchApproval(_ storeId: String, _ entry: Attempt) {
        attempts[storeId] = entry
        guard stopWatching == nil else { return }
        stopWatching = dependencies.onPurchaseApproved { [weak self] approved, buyer in
            Task { @MainActor in self?.approve(approved, by: buyer) }
        }
    }

    /// Paid after "pending", "cancelled" or an error: same as a normal purchase.
    private func approve(_ storeId: String, by buyer: String?) {
        guard let entry = attempts[storeId], !entry.approved, entry.buyers.contains(buyer ?? "") else { return }
        if outcome != nil {
            // Paid with the survey of who gave up on screen: it leaves, and no exit offer.
            guard survey?.showOn == .close else { return }
            entry.approved = true
            keepReminder(entry, storeId, buyer)
            events.onFinish(true)
            return leave()
        }
        entry.approved = true
        keepReminder(entry, storeId, buyer)
        takeReceipt(storeId, buyer)
        if entry.closeOnSuccess { return finish(.purchased) }
        stayOpen(entry.productId)
    }

    private func keepReminder(_ entry: Attempt, _ storeId: String, _ buyer: String?) {
        if let text = entry.reminder { reminder = (text, storeId, buyer ?? "") }
    }

    private func stayOpen(_ productId: String) {
        paid = true
        events.onPurchased()
        lateApprovals.append(productId)
        if !storeBusy { sendApprovals() }
    }

    private func sendApprovals() {
        for productId in lateApprovals {
            send("purchaseState", [
                "isPurchasing": .bool(false), "outcome": .string("purchased"), "productId": .string(productId),
            ])
        }
        lateApprovals = []
    }

    /// An offer on its way beats the branch of the page: the outcome only goes if it does not open.
    private func report(_ status: PaywallPurchaseStatus, _ entry: Attempt, _ number: Int) {
        let name = status == .unconfirmed ? PaywallPurchaseStatus.failed.rawValue : status.rawValue
        let result: [String: JSONValue] = [
            "isPurchasing": .bool(false), "outcome": .string(name), "productId": .string(entry.productId),
        ]
        guard status != .pending, let swap = events.pendingSwap() else { return send("purchaseState", result) }
        send("purchaseState", ["isPurchasing": .bool(false)])
        Task {
            let swapped = await swap.value
            if !swapped, !entry.approved, number == self.lastAttempt { self.send("purchaseState", result) }
        }
    }

    /// The store answered: what waited for it goes on.
    private func resumeClose() {
        closeTimer?.cancel()
        closeTimer = nil
        sendApprovals()
        if let deferred { finish(deferred) }
    }

    // MARK: - Tracking

    /// Single way out: the preview generates no event.
    private func track(_ name: String, _ properties: [String: AnyCodable]) {
        if !request.isPreview { dependencies.track(name, properties) }
    }

    private func trackingProperties() -> [String: AnyCodable] {
        [
            "placement": AnyCodable(request.tracking.placement),
            "campaign_id": AnyCodable(request.tracking.campaignId),
            "audience_id": AnyCodable(request.tracking.audienceId),
            "epoch": AnyCodable(request.tracking.epoch),
            "variant_id": AnyCodable(request.tracking.variantId),
            "paywall_id": AnyCodable(request.paywallId),
            "paywall_version_id": AnyCodable(request.versionId),
        ]
    }

    /// No `close` nor decline for a paywall that never opened.
    private func trackClose(_ result: CloseOutcome) {
        guard let visibleAt else { return }
        let reason: String
        switch result {
        case .purchased: reason = "purchased"
        case .restored: reason = "restored"
        default: reason = "dismissed"
        }
        var properties = trackingProperties()
        properties["type"] = AnyCodable("closed")
        properties["reason"] = AnyCodable(reason)
        properties["duration_ms"] = AnyCodable(Int(Date().timeIntervalSince(visibleAt) * 1000))
        track("paywall", properties)
        if result == .declined { track("$paywall_decline", trackingProperties()) }
    }
}
