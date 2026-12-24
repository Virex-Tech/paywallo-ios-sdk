import Foundation

/// Up to 2.11 a purchase whose server validation failed on the network was persisted in
/// `PendingRetry` and its `transaction` event was never emitted. The route is gone, so the
/// stored request is now the only record of that sale: turn it into the event and drop it.
enum LegacyValidationMigration {
    static let path = "/sdk/purchases/validate"

    static func run(
        queue: PendingRetry,
        ledger: PurchaseLedger,
        emit: (SaleFacts) async -> Bool
    ) async {
        for item in await queue.snapshot() where item.url == path {
            guard let sale = parse(item.body) else {
                await queue.remove(item.id)
                continue
            }
            // The old SDK only queued purchases of its own.
            ledger.markOwned(sale.transactionId)
            if ledger.claim(sale.transactionId) {
                // Stays on disk for the next launch when nothing could be sent.
                guard await emit(sale) else {
                    ledger.release(sale.transactionId)
                    continue
                }
                ledger.markEmitted(sale.transactionId)
            }
            await queue.remove(item.id)
        }
    }

    static func parse(_ body: Data) -> SaleFacts? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let productId = json["product_id"] as? String, !productId.isEmpty,
              let transactionId = json["transaction_id"] as? String, !transactionId.isEmpty
        else { return nil }

        let signed = signedPayload(json["receipt_data"] as? String)
        // Access received from a family or an organization is not a sale.
        if let ownership = signed?["inAppOwnershipType"] as? String, ownership != "PURCHASED" { return nil }
        let listPrice = (json["price_local"] as? NSNumber)?.doubleValue
        var sale = SaleFacts(
            productId: productId,
            transactionId: transactionId,
            price: listPrice,
            currency: json["currency"] as? String,
            fullPrice: listPrice
        )
        sale.distinctId = json["distinct_id"] as? String
        sale.paywallId = json["paywall_placement"] as? String
        sale.variantId = json["variant_key"] as? String
        // The JWS carries what was really charged; `price` is in thousandths.
        if let milli = (signed?["price"] as? NSNumber)?.doubleValue {
            sale.price = milli / 1000
            if let currency = signed?["currency"] as? String {
                sale.currency = currency
                sale.priceFromStore = true
            }
        }
        sale.isFreeTrial = signed?["offerDiscountType"] as? String == "FREE_TRIAL"
        sale.timestamp = (signed?["purchaseDate"] as? NSNumber)?.doubleValue
        return sale
    }

    private static func signedPayload(_ jws: String?) -> [String: Any]? {
        let parts = (jws ?? "").split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
