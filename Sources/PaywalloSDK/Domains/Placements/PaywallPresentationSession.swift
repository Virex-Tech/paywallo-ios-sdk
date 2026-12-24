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
    func dismiss() async
}

enum PaywallPurchaseStatus: Equatable {
    case purchased, cancelled, pending, failed

    init(_ result: PurchaseResult) {
        if result.success {
            self = .purchased
        } else if result.pending {
            self = .pending
        } else {
            self = result.error?.userCancelled == true ? .cancelled : .failed
        }
    }
}

/// What one presentation needs from the SDK and the system.
struct PresentationDependencies {
    var loadStoreProducts: ([String]) async -> [StoreProductInfo]
    var purchase: (_ storeProductId: String, _ paywallId: String, _ variantId: String) async -> PaywallPurchaseStatus
    var restore: () async -> Bool
    /// The paywall closed while the purchase was still running.
    var abandonPurchase: () -> Void = {}
    /// Calls back with the store product id of a pending purchase that got approved.
    var onPurchaseApproved: (@escaping (String) -> Void) -> () -> Void
    var track: (String, [String: AnyCodable]) -> Void
    var openURL: @MainActor (String) -> Void = { _ in }
    var haptic: @MainActor (String) -> Void = { _ in }
    var requestReview: @MainActor () -> Void = {}
    var requestPermission: (String) async -> String = { _ in "unsupported" }
    var language: () -> (current: String, fallback: String)
    var loadTimeoutMs = 10_000
    /// Longest a close waits for a running purchase or restore.
    var closeTimeoutMs = 15_000
}

/// One presentation, from `present` to its result. No UIKit here, so it is testable.
@MainActor
final class PaywallPresentationSession {
    private static let loadFailed = CloseOutcome.loadFailed

    private let request: PresentRequest
    private let events: PresentEvents
    private let dependencies: PresentationDependencies
    private weak var surface: PaywallSurface?

    private var outcome: CloseOutcome?
    private var continuation: CheckedContinuation<CloseOutcome, Never>?
    private var products: Task<PaywallProducts, Never>?
    private var storeIds: [String: String] = [:]
    private var dataRequested = false
    private var dataSent = false
    private(set) var isBusy = false
    private var isPurchasing = false
    private var closeTimer: Task<Void, Never>?
    /// A close asked for while a purchase or restore was running.
    private var deferred: CloseOutcome?
    private var reloaded = false
    private var visibleAt: Date?
    private var seenIds: Set<String> = []
    private var loadTimer: Task<Void, Never>?
    private var awaited: Set<String> = []
    private var stopWatching: (() -> Void)?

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
    }

    /// Resolves once the paywall left the screen.
    func run() async -> CloseOutcome {
        let entries = request.products
        let introOffer = request.settings["introOffer"]?.stringValue ?? "automatic"
        let load = dependencies.loadStoreProducts
        products = Task {
            let ids = Array(Set(PaywallProductsBuilder.storeIds(entries).values))
            let store = ids.isEmpty ? [] : await load(ids)
            return PaywallProductsBuilder.build(entries, store: store, introOffer: introOffer)
        }
        startLoadTimer()
        if let storeId = request.awaitedProductId { awaitApproval(storeId) }
        return await withCheckedContinuation { continuation in
            if let outcome {
                self.finalize(continuation, outcome)
            } else {
                self.continuation = continuation
            }
        }
    }

    func handle(_ raw: String) {
        guard outcome == nil, let message = BridgeMessageV2.parse(raw) else { return }
        if let id = message.id, !seenIds.insert(id).inserted { return }

        switch message.body {
        case .ready: ready()
        case .close: finish(.declined)
        case .purchase(let productId): Task { await self.purchase(productId) }
        case .restore: Task { await self.restore() }
        case .openURL(let url): dependencies.openURL(url)
        case .haptic(let style): dependencies.haptic(style)
        case .requestReview: dependencies.requestReview()
        case .requestPermission(let permission):
            Task {
                let status = await self.dependencies.requestPermission(permission)
                self.send("permissionResult", ["permission": .string(permission), "status": .string(status)])
            }
        case .customAction(let name): events.onCustomAction(name)
        case .customPlacement(let name, let params): events.onCustomPlacement(name, params)
        case .setUserAttributes(let attributes): events.onUserAttributes(attributes)
        case .pageView(let pageId, let pageName, let index):
            var properties = trackingProperties()
            properties["pageId"] = AnyCodable(pageId)
            properties["pageName"] = AnyCodable(pageName)
            properties["index"] = AnyCodable(index)
            dependencies.track("$paywall_page_view", properties)
        }
    }

    /// The renderer died: reload once, then `load_failed`.
    func crashed() {
        guard outcome == nil else { return }
        if reloaded { return finish(Self.loadFailed) }
        reloaded = true
        dataRequested = false
        dataSent = false
        seenIds = []
        // Without a new timer, a reload stuck on a visible paywall would stay blank.
        startLoadTimer()
        surface?.reload()
    }

    func loadError() {
        if visibleAt == nil || reloaded { finish(Self.loadFailed) }
    }

    func finish(_ result: CloseOutcome) {
        guard outcome == nil else { return }
        // The charge may still go through: decide once the store answered.
        if isBusy, result != .purchased, result != .restored {
            deferred = result
            startCloseTimer()
            return
        }
        close(result)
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
            self.close(deferred)
        }
    }

    private func close(_ result: CloseOutcome) {
        outcome = result
        loadTimer?.cancel()
        closeTimer?.cancel()
        stopWatching?()
        events.onFinish(isBusy)
        trackClose(result)
        if let continuation {
            self.continuation = nil
            finalize(continuation, result)
        }
    }

    private func finalize(_ continuation: CheckedContinuation<CloseOutcome, Never>, _ result: CloseOutcome) {
        let surface = surface
        Task {
            await surface?.dismiss()
            continuation.resume(returning: result)
        }
    }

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
        dependencies.track("paywall", properties)
        events.onVisible()
    }

    private func sendPaywallData() async {
        guard let loaded = await products?.value, outcome == nil else { return }
        // Without a single store product the paywall would show no price.
        guard loaded.resolved else { return finish(Self.loadFailed) }
        storeIds = loaded.storeIds
        let language = dependencies.language()
        let slots = request.productSlots.map { slot -> JSONValue in
            var fields: [String: JSONValue] = ["slot": .string(slot.slot), "productId": .string(slot.productId)]
            if let isDefault = slot.isDefault { fields["isDefault"] = .bool(isDefault) }
            return .object(fields)
        }
        surface?.inject(BridgeMessageV2.script(type: "context", data: request.context))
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

    private func send(_ type: String, _ data: [String: JSONValue]) {
        guard outcome == nil else { return }
        surface?.inject(BridgeMessageV2.script(type: type, data: .object(data)))
    }

    private func notify(_ notice: PaywallNotice) {
        surface?.notify(notice.text(language: dependencies.language().current))
    }

    private func awaitApproval(_ storeId: String?) {
        guard let storeId else { return }
        awaited.insert(storeId)
        guard stopWatching == nil else { return }
        stopWatching = dependencies.onPurchaseApproved { [weak self] approved in
            Task { @MainActor in
                guard let self, self.awaited.contains(approved) else { return }
                self.finish(.purchased)
            }
        }
    }

    private func purchase(_ productId: String) async {
        guard !isBusy, visibleAt != nil, outcome == nil else { return }
        isBusy = true
        isPurchasing = true
        events.onStoreStart()
        send("purchaseState", ["isPurchasing": .bool(true)])
        let storeId = storeIds[productId]
        var status = PaywallPurchaseStatus.failed
        if let storeId {
            status = await dependencies.purchase(storeId, request.paywallId, request.tracking.variantId)
        }
        isBusy = false
        isPurchasing = false
        guard outcome == nil else { return }
        closeTimer?.cancel()
        closeTimer = nil
        if status == .purchased { return finish(.purchased) }
        if let deferred { return finish(deferred) }
        send("purchaseState", ["isPurchasing": .bool(false)])
        switch status {
        case .failed:
            awaitApproval(storeId)
            notify(.purchaseFailed)
            events.onPurchaseProblem("transaction_fail", storeId ?? productId)
        case .cancelled:
            // The store may still charge it: the paywall then closes as purchased.
            awaitApproval(storeId)
            events.onPurchaseProblem("transaction_abandon", storeId ?? productId)
        case .pending:
            notify(.purchasePending)
            awaitApproval(storeId)
        case .purchased:
            break
        }
    }

    private func restore() async {
        guard !isBusy, visibleAt != nil, outcome == nil else { return }
        isBusy = true
        events.onStoreStart()
        send("restoreState", ["isRestoring": .bool(true)])
        let restored = await dependencies.restore()
        isBusy = false
        guard outcome == nil else { return }
        closeTimer?.cancel()
        closeTimer = nil
        if restored { return finish(.restored) }
        if let deferred { return finish(deferred) }
        send("restoreState", ["isRestoring": .bool(false)])
        notify(.restoreEmpty)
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
        dependencies.track("paywall", properties)
        if result == .declined { dependencies.track("$paywall_decline", trackingProperties()) }
    }
}
