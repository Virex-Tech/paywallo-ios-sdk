import Foundation

/// A sale inside a request of the queue, read from the bytes that were saved.
struct SaleEvent {
    /// The server refuses the sale itself with these. Every other answer that is not a 2xx may change.
    static let refusals: Set<Int> = [400, 422]

    /// The list of the server (`IngestTranslator`): any other `transaction` counts as revenue there.
    private static let notSales: Set<String> = ["refunded", "canceled", "cancelled", "failed", "expired"]

    static func isSale(_ name: String, type: Any?) -> Bool {
        name == "transaction" && !notSales.contains(type as? String ?? "")
    }

    /// The id of the event that reports a StoreKit transaction, the same whoever reports it. StoreKit
    /// hands over again, on every launch, what the app has not finished, and a second id would make the
    /// server move the sale to the person of that day. It carries the whole 64-bit number, so two
    /// transactions never share one. Nil for what is not a number of the store.
    static func id(ofTransaction transactionId: String) -> String? {
        guard let number = UInt64(transactionId) else { return nil }
        let hex = String(format: "%016llx", number).map(String.init)
        return "70617977-616c-400\(hex[0])-8\(hex[1...3].joined())-\(hex[4...].joined())"
    }

    let id: String
    let transactionId: String
    /// Without amount and currency the server answers 400.
    let hasPrice: Bool

    init?(url: String, body: Data) {
        guard url == EventBatcher.v2BatchEndpoint,
              let envelope = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let event = (envelope["events"] as? [[String: Any]])?.first(where: {
                  Self.isSale($0["name"] as? String ?? "", type: ($0["payload"] as? [String: Any])?["type"])
              })
        else { return nil }
        let payload = event["payload"] as? [String: Any] ?? [:]
        id = event["id"] as? String ?? ""
        transactionId = (payload["transaction_id"] ?? payload["tx_id"]) as? String ?? ""
        hasPrice = payload["amount"] is NSNumber && payload["currency"] is String
    }
}

/// `POST /sdk/purchases/validate`, which the server no longer has. Up to 2.11.2 the sale was only sent
/// after its answer, so a validation left in the queue may be the only trace of a purchase.
enum OldValidation {
    static let path = "/sdk/purchases/validate"

    /// What Apple signed about the purchase. `price` is in thousandths.
    private struct Receipt: Decodable {
        var purchaseDate: Double?
        var price: Double?
        var currency: String?
        var offerDiscountType: String?
        var transactionReason: String?
    }

    private struct Body: Decodable {
        let transaction_id: String
        let product_id: String
        var receipt_data: String?
        var price_local: Double?
        var currency: String?
        var distinct_id: String?
        var paywall_placement: String?
        var variant_key: String?
    }

    /// The sale this validation stood for, as 2.11.3 would have sent it that day. `body` is nil when it
    /// stands for none: `purchase()` always knew the price and asked right after the purchase, while
    /// `restore()` also asked about purchases of long ago, which may be counted already, and wrote 0 and
    /// USD for a product it had not loaded. What is still open in the store comes back by itself.
    static func sale(from item: PendingItem) -> (transactionId: String, body: Data?) {
        guard let old = try? JSONDecoder().decode(Body.self, from: item.body) else { return ("?", nil) }
        let receipt = receipt(old.receipt_data)
        let isTrial = receipt.offerDiscountType == "FREE_TRIAL"

        let price = old.price_local ?? 0
        let paid = receipt.price.map { ($0 / 1_000, receipt.currency) } ?? ((price * 1_000).rounded() / 1_000, old.currency)
        guard price > 0, item.nextAt - (receipt.purchaseDate ?? item.nextAt) < 86_400_000,
              let currency = paid.1, isTrial || paid.0 > 0
        else { return (old.transaction_id, nil) }

        var payload: [String: AnyCodable] = [
            "type": AnyCodable(isTrial ? "trial_started" : receipt.transactionReason == "RENEWAL" ? "renewed" : "completed"),
            "tx_id": AnyCodable(old.transaction_id),
            "product_id": AnyCodable(old.product_id),
            "amount": AnyCodable(isTrial ? 0.0 : paid.0),
            "currency": AnyCodable(currency),
        ]
        payload["paywall_id"] = old.paywall_placement.map { AnyCodable($0) }
        payload["variant_id"] = old.variant_key.map { AnyCodable($0) }

        var context = IngestContext()
        context.distinctId = old.distinct_id
        context.platform = PaywalloConstants.sdkPlatform
        context.sdkVersion = PaywalloConstants.sdkVersion
        let event = IngestEvent(
            id: SaleEvent.id(ofTransaction: old.transaction_id) ?? item.id,
            family: EventFamily.transaction.rawValue,
            timestamp: Int64(receipt.purchaseDate ?? Date().timeIntervalSince1970 * 1_000),
            payload: payload
        )
        return (old.transaction_id, try? JSONEncoder().encode(IngestEnvelope(context: context, events: [event])))
    }

    private static func receipt(_ jws: String?) -> Receipt {
        let parts = (jws ?? "").split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return Receipt() }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) } ?? Receipt()
    }
}
