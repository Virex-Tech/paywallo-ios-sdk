import Foundation

#if canImport(StoreKit)
import StoreKit

// MARK: - Transaction Update Types

public enum TransactionUpdateType: String {
    case renewed
    case refunded
    case canceled
}

public struct TransactionUpdate {
    public let transactionId: String
    public let productId: String
    public let updateType: TransactionUpdateType
    public let transactionDate: Date
    /// What Apple charged, read from the transaction: the product may not be loaded.
    let price: StorePrice
    /// Nil for a consumable: the app may still have to deliver it, and finds it among the unfinished.
    let finish: (() async -> Void)?
}

/// What the App Store recorded in a transaction.
struct StorePrice {
    /// Nil when this transaction does not say.
    var amount: Double?
    var currency: String?
    /// The person paid nothing yet.
    var isFreeTrial = false

    init(amount: Decimal?, currency: String?, isFreeTrial: Bool = false) {
        // Read from the text: `NSDecimalNumber.doubleValue` turns 59.99 into 59.989999999999995.
        self.amount = amount.flatMap { Double($0.description) }
        self.currency = currency
        self.isFreeTrial = isFreeTrial
    }
}

// MARK: - StoreKitManager

@available(iOS 15.0, macOS 12.0, *)
public final class StoreKitManager: @unchecked Sendable {
    public static let shared = StoreKitManager()

    private var transactionListener: Task<Void, Never>?
    private var finishedTransactions: Set<UInt64> = []
    private var onTransactionUpdate: ((TransactionUpdate) -> Void)?
    private var debug = false

    public init() {}

    // MARK: - Configure

    public func configure(onTransactionUpdate: @escaping (TransactionUpdate) -> Void, debug: Bool = false) {
        self.onTransactionUpdate = onTransactionUpdate
        self.debug = debug
        startTransactionListener()
    }

    // MARK: - Products

    public func getProducts(productIds: [String]) async throws -> [StoreKit.Product] {
        let storeProducts = try await StoreKit.Product.products(for: productIds)
        log("Fetched \(storeProducts.count) products from StoreKit")
        return storeProducts
    }

    // MARK: - Purchase

    public typealias PurchaseOutcome = (transaction: StoreKit.Transaction, jwsRepresentation: String)

    public func purchase(_ product: StoreKit.Product, distinctId: String?) async throws -> PurchaseOutcome? {
        var options: Set<StoreKit.Product.PurchaseOption> = []

        if let distinctId = distinctId {
            let stripped = stripAnonPrefix(distinctId)
            if let uuid = UUID(uuidString: stripped), isValidUUIDv4(uuid) {
                options.insert(.appAccountToken(uuid))
                log("appAccountToken set: \(uuid)")
            } else {
                log("distinctId '\(stripped)' is not a valid UUID v4, skipping appAccountToken")
            }
        }

        let result = try await product.purchase(options: options)

        switch result {
        case .success(let verificationResult):
            let transaction = try Self.verified(verificationResult)
            log("Purchase verified: txn \(transaction.id)")
            return (transaction, verificationResult.jwsRepresentation)
        case .userCancelled:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled)
        case .pending:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase)
        @unknown default:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed)
        }
    }

    /// Nobody judges the receipt after this point, so what Apple could not verify is not a sale. It
    /// stays unfinished.
    static func verified<Signed>(_ result: VerificationResult<Signed>) throws -> Signed {
        switch result {
        case .verified(let signed):
            return signed
        case .unverified(_, let error):
            throw PurchaseErrorFactory.create(
                PurchaseErrorCode.validationFailed,
                message: "Transaction verification failed: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Finish Transaction

    public func finishTransaction(_ transaction: StoreKit.Transaction) async {
        // Idempotency guard
        guard !finishedTransactions.contains(transaction.id) else {
            log("Transaction \(transaction.id) already finished, skipping")
            return
        }
        finishedTransactions.insert(transaction.id)
        await transaction.finish()
        log("Finished transaction \(transaction.id)")
    }

    // MARK: - Active Transactions

    public func getActiveTransactions() async -> [StoreKit.Transaction] {
        await getActiveEntitlements().map { $0.transaction }
    }

    /// Active entitlements paired with their JWS representation.
    ///
    /// `restore()` returns the signed payload as `receipt` and `StoreKit.Transaction`
    /// alone does not carry it — only the enclosing `VerificationResult` does.
    public func getActiveEntitlements() async -> [PurchaseOutcome] {
        var entitlements: [PurchaseOutcome] = []
        for await result in StoreKit.Transaction.currentEntitlements {
            switch result {
            case .verified(let transaction):
                entitlements.append((transaction, result.jwsRepresentation))
            case .unverified:
                break
            }
        }
        return entitlements
    }

    // MARK: - Transaction Listener

    private func startTransactionListener() {
        transactionListener?.cancel()
        transactionListener = Task.detached { [weak self] in
            for await result in StoreKit.Transaction.updates {
                await self?.handleTransactionUpdate(result)
            }
        }
        log("Transaction listener started")
    }

    private func handleTransactionUpdate(_ result: VerificationResult<StoreKit.Transaction>) async {
        switch result {
        case .verified(let transaction):
            if let update = normalizeTransactionUpdate(transaction) {
                log("Transaction update: \(update.updateType.rawValue) for \(update.productId)")
                onTransactionUpdate?(update)
            }
        case .unverified(let transaction, let error):
            log("Unverified transaction update \(transaction.id): \(error.localizedDescription)")
        }
    }

    // MARK: - Normalize Transaction Update

    func normalizeTransactionUpdate(_ transaction: StoreKit.Transaction) -> TransactionUpdate? {
        let updateType: TransactionUpdateType

        if transaction.revocationDate != nil {
            // Transaction was revoked/refunded
            updateType = .refunded
        } else if let expirationDate = transaction.expirationDate, expirationDate < Date() {
            // Subscription expired / canceled
            updateType = .canceled
        } else if transaction.isUpgraded {
            // Upgraded = effectively canceled old sub
            updateType = .canceled
        } else {
            // New purchase or renewal
            updateType = .renewed
        }

        return TransactionUpdate(
            transactionId: String(transaction.id),
            productId: transaction.productID,
            updateType: updateType,
            transactionDate: transaction.purchaseDate,
            price: Self.price(of: transaction),
            finish: transaction.productType == .consumable ? nil : { [weak self] in await self?.finishTransaction(transaction) }
        )
    }

    /// The price of the day of the purchase, with the offer applied. Both fields come in the signed
    /// transaction since iOS 15.
    static func price(of transaction: StoreKit.Transaction) -> StorePrice {
        let currency: String?
        if #available(iOS 16.0, macOS 13.0, *) {
            currency = transaction.currency?.identifier
        } else {
            currency = transaction.currencyCode
        }
        return StorePrice(
            amount: transaction.price,
            currency: currency,
            isFreeTrial: transaction.offerPaymentModeStringRepresentation == "FREE_TRIAL"
        )
    }

    // MARK: - Helpers

    private func stripAnonPrefix(_ distinctId: String) -> String {
        let prefix = "$paywallo_anon:"
        if distinctId.hasPrefix(prefix) {
            return String(distinctId.dropFirst(prefix.count))
        }
        return distinctId
    }

    private func isValidUUIDv4(_ uuid: UUID) -> Bool {
        // UUID v4: byte 6 has top nibble = 4, byte 8 has top 2 bits = 10
        let bytes = uuid.uuid
        let version = (bytes.6 & 0xF0) >> 4
        let variant = (bytes.8 & 0xC0) >> 6
        return version == 4 && variant == 2
    }

    // MARK: - Dispose

    public func dispose() {
        transactionListener?.cancel()
        transactionListener = nil
        finishedTransactions.removeAll()
        log("Disposed")
    }

    private func log(_ message: String) {
        guard debug else { return }
        print("[Paywallo:StoreKit] \(message)")
    }
}

#endif
