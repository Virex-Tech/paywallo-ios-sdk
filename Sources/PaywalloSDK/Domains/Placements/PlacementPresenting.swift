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
    var surveys: [Survey] = []
    /// Draft opened by the editor's QR code (PREVIA.md): no event, no store, nothing recorded.
    var isPreview = false
    /// Decided for a tester: it opens in test mode.
    var isTest = false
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
    /// From here until it leaves the screen, the paywall is in test mode: the store is simulated.
    var onTestMode: @MainActor () -> Void = {}
    /// Paid with `closeOnSuccess: false`: the paywall is still open.
    var onPurchased: @MainActor () -> Void = {}
    /// The offer for the purchase that just failed: `true` once it took over the screen.
    var pendingSwap: @MainActor () -> Task<Bool, Never>? = { nil }
    /// `nil` when the app does not answer callbacks.
    var onCustomCallback: (@MainActor (PlacementCallbackRequest) async -> PlacementCallbackReply)?
    /// Draws the survey and marks it as shown.
    var claimSurvey: @MainActor (Survey) -> Bool = { _ in false }
    /// The user who saw the paywall is no longer the current one.
    var surveyOwnerChanged: @MainActor () -> Bool = { false }
    /// The paywall has its result. `mayHavePaid` when the store never said whether it charged;
    /// called again with `true` when the charge lands over the survey of who gave up.
    var onFinish: @MainActor (_ mayHavePaid: Bool) -> Void = { _ in }
}

/// The UI layer behind `register`.
@MainActor
protocol PlacementPresenting: AnyObject {
    /// `false` when there is nothing on screen to present from.
    var isAvailable: Bool { get }
    var isPresenting: Bool { get }
    /// A purchase, restore or survey is running on the open paywall: nothing may replace it.
    var isBusy: Bool { get }
    /// What is on screen is the editor's preview, which gives way to the app's paywalls.
    var isPreviewing: Bool { get }
    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome
    func preload(_ request: PresentRequest) async
    func dismiss()
    /// Closes the preview and waits for it to leave the screen.
    func closePreview() async
    /// reset(): the open survey leaves without an answer.
    func dropSurvey()
}

extension PlacementPresenting {
    var isPreviewing: Bool { false }
    func closePreview() async {}
    func dropSurvey() {}
}
