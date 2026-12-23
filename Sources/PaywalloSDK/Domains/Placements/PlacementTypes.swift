import Foundation

public enum PlacementSkipReason: String, Sendable {
    case placementNotFound = "placement_not_found"
    case noAudienceMatch = "no_audience_match"
    case holdout
}

public enum PlacementDismissResult: String, Sendable {
    case purchased, declined, restored
}

public final class PlacementError: PaywalloError {
    public init(code: String, message: String? = nil) {
        super.init(domain: "placements", code: code, message: message ?? code)
    }
}

public enum PlacementErrorCode {
    public static let invalidPlacement = "invalid_placement"
    public static let notReady = "not_ready"
    public static let noPresenter = "no_presenter"
    public static let configUnavailable = "config_unavailable"
    public static let alreadyPresented = "already_presented"
    public static let loadFailed = "load_failed"
}

/// Callbacks of `register`, all delivered on the main thread.
public struct PlacementHandler {
    public var onPresent: (() -> Void)?
    public var onDismiss: ((PlacementDismissResult) -> Void)?
    public var onSkip: ((PlacementSkipReason) -> Void)?
    public var onError: ((PlacementError) -> Void)?
    public var onCustomAction: ((String) -> Void)?

    public init(
        onPresent: (() -> Void)? = nil,
        onDismiss: ((PlacementDismissResult) -> Void)? = nil,
        onSkip: ((PlacementSkipReason) -> Void)? = nil,
        onError: ((PlacementError) -> Void)? = nil,
        onCustomAction: ((String) -> Void)? = nil
    ) {
        self.onPresent = onPresent
        self.onDismiss = onDismiss
        self.onSkip = onSkip
        self.onError = onError
        self.onCustomAction = onCustomAction
    }
}

/// What `register` would do right now, without recording or presenting anything.
public enum PaywalloPresentationResult {
    case paywall(paywallId: String, campaignId: String, audienceId: String, variantId: String)
    case holdout(campaignId: String, audienceId: String, variantId: String)
    case skipped(PlacementSkipReason)
    case error(PlacementError)
}

enum PlacementName {
    /// Placements the SDK fires by itself; `register` refuses them.
    static let automatic: Set<String> = [
        "app_install", "app_launch", "session_start", "deepLink_open",
        "paywall_decline", "transaction_abandon", "transaction_fail",
    ]

    /// `^[a-z][a-z0-9_]{0,63}$`, not an ingest family, not automatic.
    static func isValid(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...64).contains(bytes.count), (97...122).contains(bytes[0]),
              bytes.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 })
        else { return false }
        return EventFamilies.detectFamily(name) == .custom && name != "custom" && !automatic.contains(name)
    }
}
