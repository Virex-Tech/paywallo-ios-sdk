import Foundation

/// Up to 2.11 a purchase whose server validation failed on the network was persisted in
/// `PendingRetry` and its `transaction` event was never emitted. The route is gone, so the
/// stored request points at that sale: it becomes the event once the store confirms it.
enum LegacyValidationMigration {
    static let path = "/sdk/purchases/validate"

    /// What the store does not know. The product, the price and the date are the store's.
    private struct Request {
        let transactionId: String
        let distinctId: String?
        let paywallId: String?
        let variantId: String?
        /// Only `purchase()` knew the paywall and always sent the price of the product it bought.
        /// The old `restore()` queued every active entitlement, others' included.
        let isOurs: Bool
    }

    #if canImport(StoreKit)
    /// `confirmed`: the verified transaction the store has under this id.
    static func run(
        queue: PendingRetry,
        ledger: PurchaseLedger,
        confirmed: (String) async -> IncomingTransaction?,
        emit: (SaleFacts) async -> Bool
    ) async {
        for item in await queue.snapshot() where item.url == path {
            guard let request = parse(item.body) else {
                await queue.remove(item.id)
                continue
            }
            let id = request.transactionId
            let transaction = await confirmed(id)
            if request.isOurs, let transaction, transaction.isPurchase, transaction.isOwnPurchase {
                ledger.markOwned(id)
            }
            if !ledger.wasEmitted(id) {
                // Stays on disk for the next launch: the store may be on another account now.
                guard let transaction else { continue }
                var sale = await transaction.facts()
                sale.distinctId = request.distinctId
                sale.paywallId = request.paywallId
                sale.variantId = request.variantId
                if !transaction.isPurchase { sale.kind = "renewed" }
                // Access received from a family or an organization is not a sale, and the server
                // reads a zero amount as the start of a free trial.
                let isSale = transaction.isOwnPurchase && (sale.isFreeTrial || sale.price != 0)
                if isSale, ledger.claim(id) {
                    guard await emit(sale) else {
                        ledger.release(id)
                        continue
                    }
                    ledger.markEmitted(id)
                }
            }
            await queue.remove(item.id)
        }
    }
    #endif

    /// `nil` for what names no transaction: the request is dropped.
    private static func parse(_ body: Data) -> Request? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let transactionId = json["transaction_id"] as? String, !transactionId.isEmpty
        else { return nil }
        return Request(
            transactionId: transactionId,
            distinctId: json["distinct_id"] as? String,
            paywallId: json["paywall_placement"] as? String,
            variantId: json["variant_key"] as? String,
            isOurs: json["paywall_placement"] != nil || json["variant_key"] != nil
                || ((json["price_local"] as? NSNumber)?.doubleValue ?? 0) > 0
        )
    }
}
