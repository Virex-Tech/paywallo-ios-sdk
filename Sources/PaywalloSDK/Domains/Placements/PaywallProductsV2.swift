import Foundation

/// Product as the renderer receives it: every id is the Paywallo UUID, the store id goes
/// in `storeProductId`.
struct PaywallProducts {
    let products: [JSONValue]
    let hasIntroductoryOffer: Bool
    /// UUID → store product id.
    let storeIds: [String: String]
    /// Some product was found in the store (or none has a store id here).
    let resolved: Bool
    /// Store ids with a free trial, whoever is eligible.
    let trialIds: Set<String>
}

struct StoreProductInfo {
    let product: Product
    var isEligibleForIntro: Bool
    /// ISO 8601 (`P3D`), only for a free trial offer.
    var trialPeriod: String? = nil
    var trialDays: Int? = nil
    /// Paid introductory offer.
    var introductoryPrice: String? = nil
    var introductoryPriceValue: Double? = nil
}

enum PaywallProductsBuilder {
    private static let introKeys = ["freeTrialPeriod", "trialDays", "introductoryPrice", "introductoryPriceValue"]
    /// The renderer computes these from `priceValue` and `subscriptionPeriod`, the same on
    /// every platform.
    private static let perPeriodKeys = ["pricePerDay", "pricePerWeek", "pricePerMonth"]

    static func storeIds(_ products: [(id: String, product: ConfigProduct)]) -> [String: String] {
        var ids: [String: String] = [:]
        for entry in products {
            if let storeId = entry.product.appleProductId, !storeId.isEmpty { ids[entry.id] = storeId }
        }
        return ids
    }

    static func build(
        _ products: [(id: String, product: ConfigProduct)],
        store: [StoreProductInfo],
        introOffer: String
    ) -> PaywallProducts {
        let ids = storeIds(products)
        let byStoreId = Dictionary(store.map { ($0.product.productId, $0) }, uniquingKeysWith: { first, _ in first })
        var eligible = false
        var found = false

        let built = products.map { entry -> JSONValue in
            var fields: [String: JSONValue] = [:]
            let storeId = ids[entry.id]
            if let info = storeId.flatMap({ byStoreId[$0] }) {
                found = true
                if info.isEligibleForIntro { eligible = true }
                if let data = try? JSONEncoder().encode(info.product),
                   let encoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
                    fields = encoded.objectValue ?? [:]
                }
                // The public `Product` carries display text; the renderer wants ISO 8601, and
                // only for who can actually get the offer.
                (introKeys + perPeriodKeys).forEach { fields[$0] = nil }
                if introOffer != "never", introOffer == "always" || info.isEligibleForIntro {
                    if let period = info.trialPeriod { fields["freeTrialPeriod"] = .string(period) }
                    if let days = info.trialDays { fields["trialDays"] = .number(Double(days)) }
                    if let price = info.introductoryPrice { fields["introductoryPrice"] = .string(price) }
                    if let value = info.introductoryPriceValue { fields["introductoryPriceValue"] = .number(value) }
                }
            }
            fields["id"] = .string(entry.id)
            fields["productId"] = .string(entry.id)
            fields["name"] = .string(entry.product.name ?? "")
            fields["storeProductId"] = storeId.map { .string($0) } ?? .null
            return .object(fields)
        }

        return PaywallProducts(
            products: built,
            hasIntroductoryOffer: introOffer == "always" || (introOffer != "never" && eligible),
            storeIds: ids,
            resolved: ids.isEmpty || found,
            trialIds: Set(store.filter { $0.trialPeriod != nil }.map { $0.product.productId })
        )
    }
}
