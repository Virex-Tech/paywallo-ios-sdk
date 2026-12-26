import XCTest
@testable import PaywalloSDK

@MainActor
final class PlacementAttributesTests: XCTestCase {
    private func acquisition(
        _ attribution: AttributionCapture?, _ deepLink: DeferredDeepLink? = nil
    ) -> [String: JSONValue] {
        PlacementAttributes.user(
            distinctId: "u", properties: [:], email: nil, attribution: attribution, deepLink: deepLink
        ).filter { $0.key.hasPrefix("acquisition_") }
    }

    // MARK: - Device

    func testDeviceType() {
        func kind(_ model: String?, onMac: Bool = false) -> String? {
            PlacementAttributes.deviceType(model: model, onMac: onMac)
        }
        XCTAssertEqual(kind("iPhone"), "phone")
        XCTAssertEqual(kind("iPod touch"), "phone")
        XCTAssertEqual(kind("iPad"), "tablet")
        XCTAssertEqual(kind("iPad", onMac: true), "desktop")
        XCTAssertEqual(kind("Mac"), "desktop")
        XCTAssertEqual(kind("Apple Vision Pro"), "phone")
        XCTAssertNil(kind(nil))
    }

    func testDeviceCarriesTheStoredValuesAndLeavesOutTheUnknown() {
        _ = DeviceInfo.shared.getDeviceInfo()
        let suite = "attributes.\(UUID().uuidString)"
        let storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        func device() -> [String: JSONValue] {
            PlacementAttributes.device(PlacementAttributes.Device(
                state: PlacementState(installedAt: 0), isFirstLaunch: false, isSandbox: false,
                subscription: SubscriptionSnapshot(), storage: storage, now: 60_000
            ))
        }

        let empty = device()
        for key in ["ipCountry", "storefrontCountry", "connectionType", "subscriptionState", "minutesSinceLastPaywallView"] {
            XCTAssertNil(empty[key], key)
        }
        XCTAssertEqual(empty["minutesSinceInstall"], .number(1))
        XCTAssertNotNil(empty["isLowPowerMode"]?.boolValue)
        XCTAssertNotNil(empty["deviceType"])

        storage.set(PaywalloConstants.ipCountryKey, value: "BR")
        storage.set(PaywalloConstants.storefrontCountryKey, value: "US")
        storage.set(PaywalloConstants.connectionTypeKey, value: "wifi")
        let full = device()
        XCTAssertEqual(full["ipCountry"], .string("BR"))
        XCTAssertEqual(full["storefrontCountry"], .string("US"))
        XCTAssertEqual(full["connectionType"], .string("wifi"))
    }

    func testStorefrontCountry() {
        XCTAssertEqual(StorefrontCountry.table.count, 250)
        XCTAssertEqual(Set(StorefrontCountry.table.values).count, 250)
        let samples = [
            "BRA": "BR", "USA": "US", "PRT": "PT", "DEU": "DE", "CHE": "CH", "CHN": "CN", "CHL": "CL",
            "AUT": "AT", "AUS": "AU", "KOR": "KR", "ARE": "AE", "XKS": "XK", "mex": "MX",
        ]
        for (alpha3, alpha2) in samples {
            XCTAssertEqual(StorefrontCountry.alpha2(alpha3), alpha2, alpha3)
        }
        XCTAssertNil(StorefrontCountry.alpha2("ZZZ"))
        XCTAssertNil(StorefrontCountry.alpha2(""))
    }

    // MARK: - Subscription state

    private func state(_ value: String?, isSubscriber: Bool, secondsAfterExpiry: TimeInterval) -> String? {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let status = SubscriptionStatusResponse(
            hasActiveSubscription: true,
            subscription: TestFactories.makeSubscription(expiresAt: ISO8601DateFormatter().string(from: expiry)),
            subscriptionState: value
        )
        let answer = ConfirmedSubscription(status: status, confirmedAt: expiry.addingTimeInterval(-60))
        return answer.state(isSubscriber: isSubscriber, now: expiry.addingTimeInterval(secondsAfterExpiry))
    }

    func testAStateWithAccessStopsAtTheExpiry() {
        for value in ["active", "trial", "cancelled", "trial_cancelled"] {
            XCTAssertEqual(state(value, isSubscriber: true, secondsAfterExpiry: -30), value)
            XCTAssertNil(state(value, isSubscriber: false, secondsAfterExpiry: 30), value)
        }
    }

    func testAStateWithoutAccessIsAbsentForWhoHasAccess() {
        for value in ["none", "expired"] {
            XCTAssertNil(state(value, isSubscriber: true, secondsAfterExpiry: 30), value)
            XCTAssertEqual(state(value, isSubscriber: false, secondsAfterExpiry: 30), value)
        }
        XCTAssertEqual(state("billing_issue", isSubscriber: true, secondsAfterExpiry: 30), "billing_issue")
        XCTAssertEqual(state("billing_issue", isSubscriber: false, secondsAfterExpiry: 30), "billing_issue")
    }

    func testAnUnknownStateIsAbsent() {
        for value in ["paused", "ACTIVE", "", nil] as [String?] {
            XCTAssertNil(state(value, isSubscriber: false, secondsAfterExpiry: -30))
        }
    }

    func testAnOddSubscriptionStateDoesNotFailTheAnswer() throws {
        func decode(_ extra: String) throws -> SubscriptionStatusResponse {
            let json = #"{"has_active_subscription":true,"subscription":null\#(extra)}"#
            return try JSONDecoder().decode(SubscriptionStatusResponse.self, from: Data(json.utf8))
        }
        let trial = try decode(#","subscriptionState":"trial""#)
        XCTAssertEqual(trial.subscriptionState, "trial")
        let saved = try JSONDecoder().decode(SubscriptionStatusResponse.self, from: JSONEncoder().encode(trial))
        XCTAssertEqual(saved.subscriptionState, "trial")

        for extra in ["", #","subscriptionState":null"#, #","subscriptionState":7"#] {
            let answer = try decode(extra)
            XCTAssertTrue(answer.hasActiveSubscription, extra)
            XCTAssertNil(answer.subscriptionState, extra)
        }
    }

    // MARK: - Acquisition

    func testAcquisitionCarriesTheUtmOfTheLink() {
        let got = acquisition(AttributionCapture(
            utmSource: "instagram", utmMedium: "cpc", utmCampaign: "summer", utmContent: "video", utmTerm: "yoga",
            gclid: "", ttclid: "tt", tiktokCampaignId: "c1", tiktokAdgroupId: "g1", tiktokAdId: "a1",
            adNetwork: "tiktok", capturedAt: "2026-12-26T00:00:00Z"
        ))
        let expected: [String: JSONValue] = [
            "acquisition_network": .string("tiktok"),
            "acquisition_source": .string("instagram"),
            "acquisition_medium": .string("cpc"),
            "acquisition_term": .string("yoga"),
            "acquisition_content": .string("video"),
            "acquisition_channel": .string("paid"),
            "acquisition_click_id_type": .string("ttclid"),
            "acquisition_campaign_name": .string("summer"),
            "acquisition_campaign_id": .string("c1"),
            "acquisition_ad_set_id": .string("g1"),
            "acquisition_ad_id": .string("a1"),
        ]
        XCTAssertEqual(got, expected)
    }

    func testTheIdsOfAnyNetworkComeBeforeTheTikTokOnes() {
        let got = acquisition(AttributionCapture(
            fbclid: "fb", tiktokCampaignId: "c1", tiktokAdgroupId: "g1", tiktokAdId: "a1",
            campaignId: "10", adsetId: "20", capturedAt: "2026-12-26T00:00:00Z"
        ))
        XCTAssertEqual(got["acquisition_campaign_id"], .string("10"))
        XCTAssertEqual(got["acquisition_ad_set_id"], .string("20"))
        XCTAssertEqual(got["acquisition_ad_id"], .string("a1"))
    }

    func testTheNamesOfTheLinkNeverMixTwoClicks() {
        let link = DeferredDeepLink(
            deeplinkId: "d", installId: "i", redirectionUrl: "https://example.com", expiresAt: "2099-01-01T00:00:00Z",
            queryParams: ["fbclid": "fb_1"], campaign: .init(name: "Summer", adsetName: "Women", adName: "Video")
        )
        func names(_ attribution: AttributionCapture?) -> [String?] {
            let got = acquisition(attribution, link)
            return ["campaign", "ad_set", "ad"].map { got["acquisition_\($0)_name"]?.stringValue }
        }
        let at = "2026-12-26T00:00:00Z"
        let own: [String?] = ["Summer", "Women", "Video"]
        XCTAssertEqual(names(nil), own)
        XCTAssertEqual(names(AttributionCapture(utmSource: "google-play", capturedAt: at)), own)
        XCTAssertEqual(names(AttributionCapture(fbclid: "fb_1", campaignId: "10", capturedAt: at)), own)
        XCTAssertEqual(
            names(AttributionCapture(utmCampaign: "winter", fbclid: "fb_2", campaignId: "11", capturedAt: at)),
            ["winter", nil, nil]
        )
        XCTAssertEqual(names(AttributionCapture(tiktokCampaignId: "c9", capturedAt: at)), [nil, nil, nil])
    }

    func testChannelOnlyWhenKnown() {
        func channel(_ attribution: AttributionCapture?) -> String? {
            acquisition(attribution)["acquisition_channel"]?.stringValue
        }
        let at = "2026-12-26T00:00:00Z"
        XCTAssertEqual(channel(AttributionCapture(fbclid: "x", capturedAt: at)), "paid")
        XCTAssertEqual(channel(AttributionCapture(adNetwork: "meta", capturedAt: at)), "paid")
        XCTAssertEqual(channel(AttributionCapture(utmMedium: "paid_social", capturedAt: at)), "paid")
        XCTAssertEqual(channel(AttributionCapture(utmMedium: "Organic", capturedAt: at)), "organic")
        XCTAssertNil(channel(AttributionCapture(utmSource: "newsletter", utmMedium: "email", capturedAt: at)))
        XCTAssertNil(channel(AttributionCapture(utmSource: "facebook", capturedAt: at)))
        XCTAssertEqual(channel(AttributionCapture(utmSource: "apple", campaignId: "10", capturedAt: at)), "paid")
        XCTAssertNil(channel(nil))
        XCTAssertTrue(acquisition(nil).isEmpty)
    }
}
