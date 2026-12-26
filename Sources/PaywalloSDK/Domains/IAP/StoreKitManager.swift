import Foundation

#if canImport(StoreKit)
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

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
    var transaction: StoreKit.Transaction? = nil
}

// MARK: - StoreKitManager

@available(iOS 15.0, macOS 12.0, *)
public final class StoreKitManager: @unchecked Sendable {
    public static let shared = StoreKitManager()

    private var transactionListener: Task<Void, Never>?
    private var finishedTransactions: Set<UInt64> = []
    private let finishedLock = NSLock()
    /// Longest wait for the store to finish a transaction.
    var finishTimeoutMs = 10_000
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
            if let uuid = PurchaseLedger.accountToken(for: distinctId) {
                options.insert(.appAccountToken(uuid))
                log("appAccountToken set: \(uuid)")
            } else {
                log("distinctId is not a valid UUID v4, skipping appAccountToken")
            }
        }

        let result = try await openSheet(product, options: options)

        switch result {
        case .success(let verificationResult):
            let jws = verificationResult.jwsRepresentation
            switch verificationResult {
            case .verified(let transaction):
                log("Purchase verified: txn \(transaction.id)")
                return (transaction, jws)
            case .unverified(_, let error):
                log("Purchase unverified: \(error.localizedDescription)")
                throw PurchaseErrorFactory.create(PurchaseErrorCode.validationFailed)
            }
        case .userCancelled:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled)
        case .pending:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase)
        @unknown default:
            throw PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed)
        }
    }

    /// Without an anchor the purchase stays pending forever on iOS 27.
    @MainActor
    private func openSheet(
        _ product: StoreKit.Product, options: Set<StoreKit.Product.PurchaseOption>
    ) async throws -> StoreKit.Product.PurchaseResult {
        #if os(iOS)
        if #available(iOS 17.0, *), let window = Self.sheetWindow() {
            // Xcode older than 16.2 does not know the view controller variant.
            #if compiler(>=6.0.3)
            if #available(iOS 18.2, *), let anchor = Self.topController(in: window) {
                return try await product.purchase(confirmIn: anchor, options: options)
            }
            #endif
            if let scene = window.windowScene {
                return try await product.purchase(confirmIn: scene, options: options)
            }
        }
        #endif
        return try await product.purchase(options: options)
    }

    #if os(iOS)
    @MainActor
    private static func sheetWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let foreground = scenes.filter { $0.activationState == .foregroundActive }
            + scenes.filter { $0.activationState == .foregroundInactive }
        return anchorWindow(
            in: foreground.map { $0.windows.filter { !$0.isHidden } },
            hasPaywall: { window in
                #if canImport(WebKit)
                return topController(in: window) is PlacementViewController
                #else
                return false
                #endif
            },
            isKey: { $0.isKeyWindow }
        )
    }

    @MainActor
    private static func topController(in window: UIWindow) -> UIViewController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top?.viewIfLoaded?.window == nil ? nil : top
    }
    #endif

    /// The window of our paywall, in whichever scene it is (even if not key); else the key
    /// window of the first scene. `scenes`: the windows of each foreground scene, active first.
    @MainActor
    static func anchorWindow<Window>(
        in scenes: [[Window]], hasPaywall: (Window) -> Bool, isKey: (Window) -> Bool
    ) -> Window? {
        if let paywall = scenes.joined().first(where: hasPaywall) { return paywall }
        let windows = scenes.first ?? []
        return windows.first(where: isKey) ?? windows.first
    }

    // MARK: - Finish Transaction

    public func finishTransaction(_ transaction: StoreKit.Transaction) async {
        await finishOnce(transaction)
    }

    func finishOnce(_ transaction: some VerifiedTransaction) async {
        // Idempotency guard
        guard claimFinish(transaction.id) else {
            log("Transaction \(transaction.id) already finished, skipping")
            return
        }
        // The sale is on disk by now. One that never ends is redelivered on the next launch.
        await withDeadline(timeoutMs: finishTimeoutMs) {
            await transaction.finish()
            self.log("Finished transaction \(transaction.id)")
        }
    }

    func claimFinish(_ id: UInt64) -> Bool {
        finishedLock.lock()
        defer { finishedLock.unlock() }
        return finishedTransactions.insert(id).inserted
    }

    // MARK: - Active Transactions

    public func getActiveTransactions() async -> [StoreKit.Transaction] {
        await getActiveEntitlements().map { $0.transaction }
    }

    /// Active entitlements paired with their JWS representation.
    ///
    /// `restore()` returns the signed payload as the receipt and `StoreKit.Transaction`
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
            transaction: transaction
        )
    }

    // MARK: - Helpers

    // MARK: - Dispose

    public func dispose() {
        transactionListener?.cancel()
        transactionListener = nil
        finishedLock.lock()
        finishedTransactions.removeAll()
        finishedLock.unlock()
        log("Disposed")
    }

    private func log(_ message: String) {
        guard debug else { return }
        print("[Paywallo:StoreKit] \(message)")
    }
}

#endif
