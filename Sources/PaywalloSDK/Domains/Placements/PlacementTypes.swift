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

/// `custom-callback` of the paywall: a question to the app (validate a coupon, for example).
public struct PlacementCallbackRequest {
    public let name: String
    /// Text, numbers and booleans only.
    public let variables: [String: Any]
}

public struct PlacementCallbackReply {
    public enum Status: String, Sendable {
        case success, failure
    }

    public let status: Status
    /// Up to 20 keys; anything but text (500 at most), numbers and booleans is dropped.
    public let data: [String: Any]

    public init(_ status: Status, data: [String: Any] = [:]) {
        self.status = status
        self.data = data
    }
}

/// Callbacks of `register`, all delivered on the main thread.
public struct PlacementHandler {
    public var onPresent: (() -> Void)?
    public var onDismiss: ((PlacementDismissResult) -> Void)?
    public var onSkip: ((PlacementSkipReason) -> Void)?
    public var onError: ((PlacementError) -> Void)?
    public var onCustomAction: ((String) -> Void)?
    /// The paywall waits up to 10 s for the answer.
    public var onCustomCallback: (@MainActor (PlacementCallbackRequest) async -> PlacementCallbackReply)?

    public init(
        onPresent: (() -> Void)? = nil,
        onDismiss: ((PlacementDismissResult) -> Void)? = nil,
        onSkip: ((PlacementSkipReason) -> Void)? = nil,
        onError: ((PlacementError) -> Void)? = nil,
        onCustomAction: ((String) -> Void)? = nil,
        onCustomCallback: (@MainActor (PlacementCallbackRequest) async -> PlacementCallbackReply)? = nil
    ) {
        self.onPresent = onPresent
        self.onDismiss = onDismiss
        self.onSkip = onSkip
        self.onError = onError
        self.onCustomAction = onCustomAction
        self.onCustomCallback = onCustomCallback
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

    /// `^[a-z][a-z0-9_]{0,63}$`, the format of callback names.
    static func isCallback(_ name: String) -> Bool {
        isIdentifier(name) && !name.utf8.contains { (65...90).contains($0) }
    }

    /// `^[A-Za-z][A-Za-z0-9_]{0,63}$`
    private static func isIdentifier(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func isLetter(_ byte: UInt8) -> Bool { (97...122).contains(byte) || (65...90).contains(byte) }
        return (1...64).contains(bytes.count) && isLetter(bytes[0])
            && bytes.allSatisfy { isLetter($0) || (48...57).contains($0) || $0 == 95 }
    }

    /// An identifier that is not an ingest family and not automatic.
    static func isValid(_ name: String) -> Bool {
        guard isIdentifier(name) else { return false }
        return EventFamilies.detectFamily(name) == .custom && name != "custom" && !automatic.contains(name)
    }
}
