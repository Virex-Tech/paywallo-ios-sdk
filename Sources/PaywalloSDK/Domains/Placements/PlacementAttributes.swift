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
        let subscription: SubscriptionSnapshot
        /// Holds what is read in the background: country of the IP and of the store, connection.
        let storage: NativeStorage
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

    /// Of the device's own clock. Gregorian and in ASCII digits whatever the user's settings.
    static func time(
        now: Double, installedAt: Double, lastViewAt: Double?, timeZone: TimeZone = .current
    ) -> [String: JSONValue?] {
        func minutes(since time: Double) -> JSONValue {
            .number(max(0, ((now - time) / 60_000).rounded(.down)))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: now / 1000)
        // Calendar counts from Sunday = 1; the contract from Monday = 1.
        let weekday = (calendar.component(.weekday, from: date) + 5) % 7 + 1
        let day = String(
            format: "%04ld-%02ld-%02ld",
            calendar.component(.year, from: date),
            calendar.component(.month, from: date),
            calendar.component(.day, from: date)
        )
        return [
            "localHour": .number(Double(calendar.component(.hour, from: date))),
            "localWeekday": .number(Double(weekday)),
            "localDate": .string(day),
            "minutesSinceInstall": minutes(since: installedAt),
            "minutesSinceLastPaywallView": lastViewAt.map { minutes(since: $0) },
        ]
    }

    /// By the model, not the interface idiom: an iPhone-only app sees `.phone` on an iPad. `nil` only
    /// when the model was not read.
    static func deviceType(model: String?, onMac: Bool) -> String? {
        guard let model else { return nil }
        if onMac || model.hasPrefix("Mac") { return "desktop" }
        if model.hasPrefix("iPad") { return "tablet" }
        return "phone"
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
        let base: [String: JSONValue?] = [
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
            "subscriptionStatus": .string(input.subscription.status.rawValue),
            "interfaceStyle": interfaceStyle.map { .string($0) },
        ]
        let process = ProcessInfo.processInfo
        let system: [String: JSONValue?] = [
            "ipCountry": known(input.storage.get(PaywalloConstants.ipCountryKey)),
            "storefrontCountry": known(input.storage.get(PaywalloConstants.storefrontCountryKey)),
            "connectionType": known(input.storage.get(PaywalloConstants.connectionTypeKey)),
            // Also true for an iPhone or iPad app running on a Mac.
            "deviceType": known(deviceType(model: info?.model, onMac: process.isMacCatalystApp)),
            "isLowPowerMode": .bool(process.isLowPowerModeEnabled),
            "appBuild": known(info?.buildNumber),
            "subscriptionState": known(input.subscription.state),
        ]
        let clock = time(now: input.now, installedAt: input.state.installedAt, lastViewAt: input.state.lastViewAt)
        return defined(base.merging(system) { _, new in new }.merging(clock) { _, new in new })
    }

    /// Only what is certain: a source nobody recognizes is neither paid nor organic.
    private static func channel(_ attribution: AttributionCapture) -> String? {
        if swHasPaidSignal(attribution) || !(attribution.campaignId ?? "").isEmpty { return "paid" }
        let isOrganic = attribution.adNetwork == "organic" || attribution.utmMedium?.lowercased() == "organic"
        return isOrganic ? "organic" : nil
    }

    private static func clickIdType(_ attribution: AttributionCapture) -> String? {
        let ids: [(type: String, value: String?)] = [
            ("fbclid", attribution.fbclid), ("ttclid", attribution.ttclid), ("gclid", attribution.gclid),
        ]
        return ids.first { !($0.value ?? "").isEmpty }?.type
    }

    /// The names come with the link of one click: beside the codes of another, they would mix two.
    private static func isSameClick(_ link: DeferredDeepLink, _ attribution: AttributionCapture?) -> Bool {
        let codes: [(key: String, value: String?)] = [
            ("fbclid", attribution?.fbclid), ("gclid", attribution?.gclid), ("ttclid", attribution?.ttclid),
            ("tiktokCampaignId", attribution?.tiktokCampaignId),
        ]
        let known = codes.filter { !($0.value ?? "").isEmpty }
        return known.isEmpty || known.contains { link.queryParams?[$0.key] == $0.value }
    }

    static func user(
        distinctId: String,
        properties: [String: AnyCodable],
        email: String?,
        attribution: AttributionCapture?,
        deepLink: DeferredDeepLink?
    ) -> [String: JSONValue] {
        let campaign = deepLink.flatMap { isSameClick($0, attribution) ? $0.campaign : nil }
        let utmCampaign = attribution?.isCampaignInherited == true ? nil : attribution?.utmCampaign
        var entries: [String: JSONValue?] = properties.mapValues { JSONValue(any: $0.value) }
        let own: [String: String?] = [
            "email": email,
            "id": distinctId,
            "acquisition_network": attribution?.adNetwork,
            "acquisition_source": attribution?.utmSource,
            "acquisition_medium": attribution?.utmMedium,
            "acquisition_term": attribution?.utmTerm,
            "acquisition_content": attribution?.utmContent,
            "acquisition_channel": attribution.flatMap { channel($0) },
            "acquisition_click_id_type": attribution.flatMap { clickIdType($0) },
            "acquisition_campaign_name": campaign?.name ?? utmCampaign,
            "acquisition_campaign_id": attribution?.campaignId ?? attribution?.tiktokCampaignId,
            "acquisition_ad_set_name": campaign?.adsetName,
            "acquisition_ad_set_id": attribution?.adsetId ?? attribution?.tiktokAdgroupId,
            "acquisition_ad_name": campaign?.adName,
            "acquisition_ad_id": attribution?.adId ?? attribution?.tiktokAdId,
        ]
        for (key, value) in own {
            entries[key] = .some(value.map { .string($0) })
        }
        entries["seed"] = .number(Double(Murmur3.bucket(distinctId: distinctId, key: "seed")))
        return defined(entries)
    }
}
