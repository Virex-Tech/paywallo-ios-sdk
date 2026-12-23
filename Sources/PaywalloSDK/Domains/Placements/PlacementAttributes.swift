import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// `device.*` and `user.*` of CONTRATO §2. Absent values are left out, never sent empty.
enum PlacementAttributes {
    struct Device {
        let state: PlacementState
        let isFirstLaunch: Bool
        let isSandbox: Bool
        let subscriptionStatus: SubscriptionSnapshot.Status
        let now: Double
    }

    private static func defined(_ entries: [String: JSONValue?]) -> [String: JSONValue] {
        entries.compactMapValues { value in
            guard let value, value != .null, value != .string("") else { return nil }
            return value
        }
    }

    private static func known(_ value: String?) -> JSONValue? {
        value.flatMap { $0 == "unknown" ? nil : .string($0) }
    }

    @MainActor
    static func device(_ input: Device) -> [String: JSONValue] {
        let info = DeviceInfo.shared.getCached()
        let locale = Locale.current
        func days(since time: Double) -> JSONValue {
            .number(max(0, ((input.now - time) / 86_400_000).rounded(.down)))
        }
        var language: String?
        var country: String?
        var currency: String?
        if #available(iOS 16.0, macOS 13.0, *) {
            language = locale.language.languageCode?.identifier
            country = locale.region?.identifier
            currency = locale.currency?.identifier
        }
        var interfaceStyle: String?
        #if canImport(UIKit)
        switch UIScreen.main.traitCollection.userInterfaceStyle {
        case .dark: interfaceStyle = "dark"
        case .light: interfaceStyle = "light"
        default: break
        }
        #endif
        return defined([
            "platform": .string("ios"),
            "appVersion": known(info?.appVersion),
            "osVersion": known(info?.systemVersion),
            "sdkVersion": .string(PaywalloConstants.sdkVersion),
            "model": known(info?.modelId),
            "locale": Locale.preferredLanguages.first.map { .string($0) },
            "language": language.map { .string($0) },
            "country": country.map { .string($0) },
            "currency": currency.map { .string($0) },
            // Minutes east of UTC (São Paulo = -180).
            "timezoneOffset": .number(Double(TimeZone.current.secondsFromGMT() / 60)),
            "isSandbox": .bool(input.isSandbox),
            "isFirstLaunch": .bool(input.isFirstLaunch),
            "daysSinceInstall": days(since: input.state.installedAt),
            "totalPaywallViews": .number(Double(input.state.views)),
            "daysSinceLastPaywallView": input.state.lastViewAt.map { days(since: $0) },
            "subscriptionStatus": .string(input.subscriptionStatus.rawValue),
            "interfaceStyle": interfaceStyle.map { .string($0) },
        ])
    }

    static func user(
        distinctId: String,
        properties: [String: AnyCodable],
        email: String?,
        attribution: AttributionCapture?,
        campaign: DeferredDeepLink.Campaign?
    ) -> [String: JSONValue] {
        var entries: [String: JSONValue?] = properties.mapValues { JSONValue(any: $0.value) }
        let own: [String: String?] = [
            "email": email,
            "id": distinctId,
            "acquisition_network": attribution?.adNetwork,
            "acquisition_campaign_name": campaign?.name ?? attribution?.utmCampaign,
            "acquisition_campaign_id": attribution?.tiktokCampaignId,
            "acquisition_ad_set_name": campaign?.adsetName,
            "acquisition_ad_set_id": attribution?.tiktokAdgroupId,
            "acquisition_ad_name": campaign?.adName,
            "acquisition_ad_id": attribution?.tiktokAdId,
        ]
        for (key, value) in own {
            entries[key] = .some(value.map { .string($0) })
        }
        entries["seed"] = .number(Double(Murmur3.bucket(distinctId: distinctId, key: "seed")))
        return defined(entries)
    }
}
