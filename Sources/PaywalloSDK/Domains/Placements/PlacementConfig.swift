import Foundation

// Mirror of GET /sdk/v2/paywall-config (CONTRATO §1). Unknown fields are ignored.

struct EntitlementRule: Decodable {
    let identifier: String
    let state: String
}

struct EntitlementFilter: Decodable {
    let mode: String
    let rules: [EntitlementRule]?
}

struct FrequencyLimit: Decodable {
    let count: Int
    let every: Int?
    let unit: String
}

struct ConfigVariant: Decodable, Equatable {
    let id: String
    let type: String
    let paywallId: String?
    let percentage: Double

    var isHoldout: Bool { type == "holdout" }
    /// A type from a newer server is neither shown nor preloaded (CONTRATO §4).
    var isKnown: Bool { isHoldout || type == "paywall" }
}

struct ConfigAudience: Decodable {
    let id: String
    let epoch: Int
    let filter: JSONValue?
    let entitlement: EntitlementFilter?
    let limit: FrequencyLimit?
    let variants: [ConfigVariant]?
}

struct ConfigCampaign: Decodable {
    let id: String
    let placements: [String]?
    let audiences: [ConfigAudience]?
}

struct ProductSlot: Codable, Equatable {
    let slot: String
    let productId: String
    let isDefault: Bool?
}

struct ConfigPaywall: Decodable {
    let versionId: String
    /// Forwarded to the renderer as received.
    let settings: JSONValue?
    let productSlots: [ProductSlot]?
    /// Kept raw: a malformed survey is dropped by `Survey.parse`, never the whole config.
    let surveys: JSONValue?

    var isGated: Bool { settings?["gating"]?.stringValue == "gated" }
}

struct ConfigProduct: Decodable, Equatable {
    let name: String?
    let type: String?
    let appleProductId: String?
    let googleProductId: String?
    let entitlements: [String]?
}

struct PlacementConfigDocument: Decodable {
    let schemaVersion: Int
    let campaigns: [ConfigCampaign]
    let paywalls: [String: ConfigPaywall]?
    let products: [String: ConfigProduct]?

    func campaigns(for placement: String) -> [ConfigCampaign] {
        campaigns.filter { $0.placements?.contains(placement) ?? false }
    }

    func paywall(_ id: String?) -> ConfigPaywall? {
        id.flatMap { paywalls?[$0] }
    }

    static func decode(_ data: Data) -> PlacementConfigDocument? {
        try? JSONDecoder().decode(PlacementConfigDocument.self, from: data)
    }
}
