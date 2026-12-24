import Foundation

struct PresentRequest {
    struct Tracking {
        let placement: String
        let campaignId: String
        let audienceId: String
        let epoch: Int
        let variantId: String
    }

    let paywallId: String
    let versionId: String
    let craftData: String
    let settings: JSONValue
    let productSlots: [ProductSlot]
    /// Keyed by the product UUID.
    let products: [(id: String, product: ConfigProduct)]
    /// `{ user, device, params }`.
    let context: JSONValue
    let tracking: Tracking
    /// End of the single load deadline, counted from the start of the content download.
    var deadline: Date? = nil
    /// A purchase the previous paywall saw cancelled or failed, which may still be charged.
    var awaitedProductId: String? = nil
}

enum CloseOutcome: Equatable {
    case purchased, restored, declined, programmatic, loadFailed
}

struct PresentEvents {
    var onVisible: @MainActor () -> Void
    var onCustomAction: @MainActor (String) -> Void
    var onCustomPlacement: @MainActor (String, [String: JSONValue]) -> Void
    var onUserAttributes: @MainActor ([String: JSONValue]) -> Void
    /// Purchase cancelled (`transaction_abandon`) or failed (`transaction_fail`).
    var onPurchaseProblem: @MainActor (_ placement: String, _ productId: String) -> Void
    /// A purchase or restore is starting.
    var onStoreStart: @MainActor () -> Void = {}
    /// The paywall has its result and is about to leave the screen. `storeStillBusy` when it
    /// gave up waiting for a purchase or restore.
    var onFinish: @MainActor (_ storeStillBusy: Bool) -> Void = { _ in }
}

/// The UI layer behind `register`.
@MainActor
protocol PlacementPresenting: AnyObject {
    /// `false` when there is nothing on screen to present from.
    var isAvailable: Bool { get }
    var isPresenting: Bool { get }
    /// A purchase or restore is running on the open paywall: nothing may replace it.
    var isBusy: Bool { get }
    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome
    func preload(_ request: PresentRequest) async
    func dismiss()
}
