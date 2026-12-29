import Foundation

#if canImport(StoreKit)
import StoreKit
#endif

#if canImport(StoreKit)
/// A verified transaction as the service handles it, whatever delivered it.
struct IncomingTransaction {
    let productId: String
    let transactionId: String
    let type: TransactionUpdateType
    let purchaseDate: Date
    /// Bought rather than renewed: `reason == .purchase` or the first of its chain.
    let isPurchase: Bool
    var facts: () async -> SaleFacts
    var finish: () async -> Void
    /// `ownershipType == .purchased`. Access from a family, organization or group is not a sale.
    var isOwnPurchase = true
    /// Set by whoever started the purchase; StoreKit keeps it on every transaction of it.
    var appAccountToken: UUID?
    /// Not `isPurchase`, but the store did not call it a renewal either.
    var isUnexplained = false
    var isConsumable = false
    /// The store calls it a renewal.
    var isRenewal = false
    /// Shared by the first purchase, the renewals and the resubscriptions; `nil` when unknown.
    var originalId: String?
}
#endif

// MARK: - IAPService

/// Classification of a validation failure.
///  - `network`: transport/timeout/5xx → keep the StoreKit transaction + enqueue retry.
///  - `server4xx`: permanent server rejection → finish the transaction.
public enum ValidationFailureKind {
    case network
    case server4xx
}

public final class IAPService: @unchecked Sendable {
    private let apiClient: ApiClient
    /// `productsCache`, `inFlight`, `abandoned` and `awaitingReceipt` are reached from any thread: under `stateLock`.
    private let stateLock = NSLock()
    private var productsCache: [String: Product] = [:]
    private var inFlight: (token: UUID, productId: String, isConsumable: Bool)?
    /// Consumables whose store call never answered: only they stay closed to a new tap.
    private var abandoned: [UUID: String] = [:]
    /// Product and buyer → consumable shown to a paywall that has not said yet it took it.
    private var awaitingReceipt: [String: String] = [:]
    private var debug: Bool
    private(set) var transactionEmitter: TransactionEmitter?
    let ledger: PurchaseLedger
    private let retryQueue: PendingRetry
    private(set) var legacyMigration: Task<Void, Never>?
    private let observerLock = NSLock()
    private var approvalObservers: [UUID: (String, String?) -> Void] = [:]
    /// Every recorded sale, renewal or refund: the cached subscription status is stale.
    /// `isSale` is `false` for a refund or cancellation.
    var onSaleSettled: ((_ isSale: Bool) -> Void)?

    /// The test mode of the SDK. An `IAPService` the app made itself follows it too.
    var testMode: () -> TestMode? = { nil }
    /// The sheet in place of the store's. With no screen to show it on (macOS), it is a purchase.
    var askTestPurchase: @MainActor (_ hasTrial: Bool) async -> TestPurchaseChoice = { hasTrial in
        #if canImport(UIKit) && canImport(WebKit)
        let labels = TestModeLabels(language: Localization.shared.getCurrentLanguage())
        return await PlacementPresenter.askTestPurchase(labels, hasTrial: hasTrial)
        #else
        return .purchase
        #endif
    }

    /// The id of old installs, whose token may differ from the one of `distinctId`.
    var anonId: () -> String? = { nil }

    private static let catalogTimeoutMs = 2000
    /// Waits of 20 ms for another delivery of the same transaction.
    private static let settleChecks = 100
    /// A new purchase is signed as it is made. Both dates are the store's.
    private static let newPurchaseSeconds: TimeInterval = 5 * 60
    /// Past periods closed in one tap: a stop for a store that never runs out of them.
    private static let maxLapsedPeriods = 100
    /// Longest wait for the product before the store sheet, and for the active purchases on a restore.
    var storeTimeoutMs = 10_000
    /// `StoreKit.Product`s, erased so the stored property needs no availability.
    var productLookup: @Sendable (String) async throws -> [Any] = { productId in
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            return try await StoreKitManager.shared.getProducts(productIds: [productId])
        }
        #endif
        return []
    }

    /// The sheet of a product `productLookup` returned, answering with a `VerifiedTransaction`;
    /// `nil` when the store sent none.
    var storeSheet: @Sendable (Any, String?) async throws -> (transaction: Any, jws: String)? = { product, distinctId in
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *), let product = product as? StoreKit.Product {
            return try await StoreKitManager.shared.purchase(product, distinctId: distinctId)
                .map { ($0.transaction, $0.jwsRepresentation) }
        }
        #endif
        return nil
    }

    /// The store still waits for this transaction to be finished.
    var isOpenInStore: @Sendable (UInt64) async -> Bool = { id in
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            for await result in StoreKit.Transaction.unfinished {
                if case .verified(let transaction) = result, transaction.id == id { return true }
            }
        }
        #endif
        return false
    }

    /// The store's own copy of a transaction, a `VerifiedTransaction`; `nil` when it has none.
    var storeTransaction: @Sendable (String) async -> Any? = { id in
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            for await result in StoreKit.Transaction.all {
                if case .verified(let transaction) = result, String(transaction.id) == id { return transaction }
            }
        }
        #endif
        return nil
    }

    /// The active purchases of the store, each a `VerifiedTransaction`.
    var storeEntitlements: @Sendable () async -> [(transaction: Any, jws: String)] = {
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            return await StoreKitManager.shared.getActiveEntitlements().map { entitlement -> (transaction: Any, jws: String) in
                (transaction: entitlement.transaction, jws: entitlement.jwsRepresentation)
            }
        }
        #endif
        return []
    }

    // Max retry attempts for loadProducts server enrichment
    private let maxLoadAttempts = 3
    private let loadRetryDelays: [UInt64] = [250_000_000, 500_000_000, 1_000_000_000] // ns

    public convenience init(apiClient: ApiClient, debug: Bool = false) {
        self.init(apiClient: apiClient, debug: debug, ledger: .shared, retryQueue: .shared)
        testMode = { PaywalloClient.shared.testMode }
        transactionEmitter = makeDefaultEmitter()
    }

    init(apiClient: ApiClient, debug: Bool, ledger: PurchaseLedger, retryQueue: PendingRetry) {
        self.apiClient = apiClient
        self.debug = debug
        self.ledger = ledger
        self.retryQueue = retryQueue
    }

    /// For an app that uses `IAPService` on its own: without an emitter no transaction would
    /// ever be finished. The SDK replaces it with its own through `setTransactionEmitter`.
    func makeDefaultEmitter() -> TransactionEmitter {
        let api = apiClient
        let batcher = EventBatcher()
        batcher.connect(to: api, queue: retryQueue, debug: debug)
        return TransactionEmitter(
            batcher: batcher,
            productProvider: { [weak self] id in self?.getProduct(id) },
            distinctIdProvider: { api.getEventContext().distinctId },
            debug: debug
        )
    }

    /// Inject a TransactionEmitter after init (avoids circular deps at construction time).
    ///
    /// Also starts the `Transaction.updates` listener: without an emitter the listener
    /// has nothing to feed, and without the listener `transaction {renewed}` never ships —
    /// which also makes the SKAN `Retained` milestone unreachable and hides refunds and
    /// cancellations from the server.
    public func setTransactionEmitter(_ emitter: TransactionEmitter) {
        self.transactionEmitter = emitter
        legacyMigration = Task { [weak self] in await self?.migrateLegacyValidations() }
        startTransactionListener()
    }

    /// Every sale, renewal or refund refreshes the cached status; only a sale makes
    /// "inactive" answers untrusted for a while.
    func keepFresh(_ subscriptions: SubscriptionManager) {
        onSaleSettled = { [weak subscriptions] isSale in
            Task {
                if isSale {
                    await subscriptions?.onPurchaseComplete()
                } else {
                    await subscriptions?.refresh()
                }
            }
        }
    }

    /// Called with the store product id and who bought when a purchase that was pending gets
    /// approved. Returns an unsubscribe closure.
    func onPurchaseApproved(_ observer: @escaping (_ productId: String, _ buyer: String?) -> Void) -> () -> Void {
        let id = UUID()
        observerLock.lock()
        approvalObservers[id] = observer
        observerLock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.observerLock.lock()
            self.approvalObservers[id] = nil
            self.observerLock.unlock()
        }
    }

    /// A product already loaded by `loadProducts`, if any.
    public func getProduct(_ productId: String) -> Product? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return productsCache[productId]
    }

    private func cache(_ products: [Product]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        for product in products {
            productsCache[product.productId] = product
        }
    }

    /// `nil` while another purchase is running. A consumable the store never answered for is
    /// free again once it is known to be paid: the tap hands it over, without the store.
    func beginPurchase(_ productId: String) -> UUID? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard inFlight == nil,
              !abandoned.values.contains(productId) || ledger.owed(productId) != nil else { return nil }
        let token = UUID()
        inFlight = (token, productId, true)
        return token
    }

    func setPurchaseKind(_ token: UUID, isConsumable: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if inFlight?.token == token { inFlight?.isConsumable = isConsumable }
    }

    func endPurchase(_ token: UUID) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if inFlight?.token == token { inFlight = nil }
        abandoned[token] = nil
    }

    private static func receiptKey(_ productId: String, _ buyer: String?) -> String {
        "\(productId)|\(buyer ?? "")"
    }

    private func awaitReceipt(_ productId: String, by buyer: String?, _ transactionId: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        awaitingReceipt[Self.receiptKey(productId, buyer)] = transactionId
    }

    /// The paywall took what `buyer` paid for this product. Without this a consumable stays owed.
    func confirmReceipt(_ productId: String, by buyer: String?) {
        stateLock.lock()
        let transactionId = awaitingReceipt.removeValue(forKey: Self.receiptKey(productId, buyer))
        stateLock.unlock()
        if let transactionId { ledger.markDelivered(transactionId) }
    }

    /// The answer of `purchase()` is the delivery, except to a paywall, which may be gone.
    private func handOver(_ result: PurchaseResult, to buyer: String?, needsReceipt: Bool) -> PurchaseResult {
        guard let paid = result.purchase else { return result }
        if needsReceipt {
            awaitReceipt(paid.productId, by: buyer, paid.transactionId)
            return result
        }
        // The screen that called is gone. Not a success, or a caller that still reads the answer
        // would deliver what the next tap gets.
        if Task.isCancelled, ledger.isOwed(paid.transactionId) { return PurchaseResult(success: false, pending: true) }
        ledger.markDelivered(paid.transactionId)
        return result
    }

    /// The paywall gave up on the running purchase, whose store call may never answer. The
    /// App Store does not charge twice for a subscription or non-consumable, so those are free
    /// to be tried again; the same consumable waits for the store.
    func abandonPurchase() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let purchase = inFlight else { return }
        if purchase.isConsumable { abandoned[purchase.token] = purchase.productId }
        inFlight = nil
    }

    private func startTransactionListener() {
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            StoreKitManager.shared.configure(
                onTransactionUpdate: { [weak self] update in
                    Task { await self?.handle(update) }
                },
                debug: debug
            )
        }
        #endif
    }

    private func currentApprovalObservers() -> [(String, String?) -> Void] {
        observerLock.lock()
        defer { observerLock.unlock() }
        return Array(approvalObservers.values)
    }

    // MARK: - Load Products

    /// Loads products by IDs: fetches from StoreKit (when available) and enriches with server data.
    /// Retries server enrichment up to 3 times with 250/500/1000ms backoff.
    public func loadProducts(productIds: [String]) async -> [Product] {
        var products: [Product] = []

        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            do {
                let storeProducts = try await StoreKitManager.shared.getProducts(productIds: productIds)
                products = storeProducts.map { storeProduct in
                    buildProductFromStoreKit(storeProduct)
                }
                log("Loaded \(products.count) products from StoreKit")
            } catch {
                log("StoreKit product fetch failed: \(error.localizedDescription)")
            }
        }
        #endif

        // Server enrichment with retry
        var attempt = 0
        var serverProducts: [ServerProductInfo] = []

        while attempt < maxLoadAttempts {
            do {
                serverProducts = try await fetchServerProducts(productIds: productIds)
                log("Server enrichment succeeded on attempt \(attempt + 1)")
                break
            } catch {
                log("Server enrichment attempt \(attempt + 1) failed: \(error.localizedDescription)")
                if attempt < maxLoadAttempts - 1 {
                    try? await Task.sleep(nanoseconds: loadRetryDelays[attempt])
                }
                attempt += 1
            }
        }

        // Enrich StoreKit products with server data, or use server fallback
        if !serverProducts.isEmpty {
            if products.isEmpty {
                // No StoreKit products — build from server data as fallback
                products = serverProducts.map { ProductFormatter.buildFromServerProduct($0) }
                log("Using server fallback for \(products.count) products")
            } else {
                // Enrich StoreKit products with server metadata
                products = products.map { product in
                    enrich(product: product, with: serverProducts)
                }
            }
        }

        cache(products)

        return products
    }

    /// StoreKit only (no server offering fallback): what a v2 paywall shows must be what
    /// the store will charge. Feeds the cache that prices the `transaction` event.
    func loadStoreProducts(productIds: [String]) async -> [StoreProductInfo] {
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            guard let storeProducts = try? await StoreKitManager.shared.getProducts(productIds: productIds) else {
                return []
            }
            var result: [StoreProductInfo] = []
            for storeProduct in storeProducts {
                let product = buildProductFromStoreKit(storeProduct)
                cache([product])
                var info = StoreProductInfo(product: product, isEligibleForIntro: false)
                if let subscription = storeProduct.subscription, let intro = subscription.introductoryOffer {
                    info.isEligibleForIntro = await subscription.isEligibleForIntroOffer
                    if intro.paymentMode == .freeTrial {
                        info.trialPeriod = isoFromSubscriptionPeriod(intro.period)
                        info.trialDays = daysFromSubscriptionPeriod(intro.period)
                    } else {
                        info.introductoryPrice = intro.displayPrice
                        info.introductoryPriceValue = NSDecimalNumber(decimal: intro.price).doubleValue
                    }
                }
                result.append(info)
            }
            return result
        }
        #endif
        return []
    }

    // MARK: - Purchase

    /// Orchestrates a purchase flow:
    /// 1. Guard against concurrent purchases
    /// 2. Invoke StoreKit purchase
    /// 3. Resolve success as soon as StoreKit 2 verifies the transaction (that is the proof)
    /// 4. Emit `transaction {completed | trial_started}` and finish
    ///
    /// A pending purchase (Ask to Buy) returns `pending: true` without error and emits nothing; its
    /// approval arrives later through `Transaction.updates`. So does a consumable paid after the
    /// calling task was cancelled: the next purchase of the same product hands it over.
    public func purchase(
        productId: String,
        distinctId: String?,
        placement: String? = nil,
        variantKey: String? = nil
    ) async -> PurchaseResult {
        // The only door of a purchase made without a paywall v2, which takes its own detour.
        if let mode = testMode(), let tester = mode.tester {
            // In its own task: the sheet stays open after the caller is cancelled.
            return await Task { await self.simulatePurchase(productId, mode, tester) }.value
        }
        return await purchase(productId: productId, distinctId: distinctId, paywallId: placement, variantId: variantKey)
    }

    /// Nothing of a sale happens here: no store, ledger, event nor server.
    private func simulatePurchase(_ productId: String, _ mode: TestMode, _ tester: String) async -> PurchaseResult {
        guard let token = beginPurchase(productId) else { return Self.alreadyRunning() }
        defer { endPurchase(token) }
        var product = getProduct(productId)
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *), product == nil, let found = await catalogProduct(productId) {
            product = buildProductFromStoreKit(found)
        }
        #endif
        let hasTrial = product?.trialDays != nil
        let ask = askTestPurchase
        let status = await mode.purchase(productId, isConsumable: product?.type == .consumable, buyer: tester) {
            await ask(hasTrial)
        }
        switch status {
        case .purchased:
            return PurchaseResult(success: true, purchase: Self.simulated(productId))
        case .cancelled:
            return PurchaseResult(success: false, error: PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled))
        default:
            return PurchaseResult(success: false, error: PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed))
        }
    }

    private static func simulated(_ productId: String) -> Purchase {
        Purchase(
            productId: productId, transactionId: "test.\(productId)",
            transactionDate: Date().timeIntervalSince1970 * 1000, receipt: "", platform: .ios
        )
    }

    private static func alreadyRunning() -> PurchaseResult {
        let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "A purchase is already in progress.")
        return PurchaseResult(success: false, error: error)
    }

    /// `needsReceipt`: a consumable only counts as handed over after `confirmReceipt`.
    func purchase(
        productId: String, distinctId: String?, paywallId: String?, variantId: String?, needsReceipt: Bool = false
    ) async -> PurchaseResult {
        // The buyer is who taps, even if the user changes before the approval.
        let buyer = distinctId.flatMap { $0.isEmpty ? nil : $0 } ?? transactionEmitter?.distinctId()
        guard let token = beginPurchase(productId) else { return Self.alreadyRunning() }

        defer { endPurchase(token) }
        // Paid before and never handed over, whoever paid: the sheet would charge it again. The
        // sale goes out on its own, under its buyer; the signed receipt is not kept.
        if let paid = ledger.owed(productId) {
            let result = PurchaseResult(success: true, purchase: Purchase(
                productId: productId, transactionId: paid.transactionId, transactionDate: paid.purchasedAt,
                receipt: "", platform: .ios
            ))
            return handOver(result, to: buyer, needsReceipt: needsReceipt)
        }
        transactionEmitter?.emitCheckoutStarted(productId: productId)

        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            // In its own task: the sheet stays open, and may charge, after the caller is cancelled.
            let result = await Task {
                await self.performStoreKitPurchase(
                    token: token, productId: productId, tappedBy: buyer, paywallId: paywallId, variantId: variantId
                )
            }.value
            return handOver(result, to: buyer, needsReceipt: needsReceipt)
        } else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.storeNotAvailable)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: paywallId)
            return PurchaseResult(success: false, error: error)
        }
        #else
        let error = PurchaseErrorFactory.create(PurchaseErrorCode.storeNotAvailable)
        transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: paywallId)
        return PurchaseResult(success: false, error: error)
        #endif
    }

    // MARK: - Device Country

    /// Returns the user's device region identifier, falling back to "US".
    public func getDeviceCountry() -> String {
        if #available(iOS 16.0, macOS 13.0, *) {
            return Locale.current.region?.identifier ?? "US"
        } else {
            return Locale.current.regionCode ?? "US"
        }
    }

    // MARK: - Private: StoreKit Purchase Flow

    #if canImport(StoreKit)
    @available(iOS 15.0, macOS 12.0, *)
    private func performStoreKitPurchase(
        token: UUID,
        productId: String,
        tappedBy: String?,
        paywallId: String?,
        variantId: String?
    ) async -> PurchaseResult {
        // Find StoreKit product
        let found: Any?
        do {
            found = try await lookUp(productId, timeoutMs: storeTimeoutMs)
        } catch {
            let message = (error as? PurchaseError)?.message ?? error.localizedDescription
            let purchaseError = PurchaseErrorFactory.create(PurchaseErrorCode.storeError, message: message)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: message, paywallId: paywallId)
            return PurchaseResult(success: false, error: purchaseError)
        }

        guard let storeProduct = found else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.productNotFound)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: "product_not_found", paywallId: paywallId)
            return PurchaseResult(success: false, error: error)
        }

        let product = storeProduct as? StoreKit.Product
        setPurchaseKind(token, isConsumable: product.map { $0.type == .consumable } ?? true)

        // While a past period is still open the store hands it back instead of selling. Each one
        // is closed and the sheet is asked for again; handed back twice, the store stands by it.
        var closed = Set<String>()
        while true {
            let answer = await askSheet(
                storeProduct, productId: productId, tappedBy: tappedBy, paywallId: paywallId, variantId: variantId
            )
            guard let lapsed = answer.lapsed, closed.count < Self.maxLapsedPeriods,
                  closed.insert(lapsed).inserted else { return answer.result }
            log("the store handed back \(lapsed), already expired: asking for the sheet again")
        }
    }

    /// One answer of the sheet. `lapsed`: the id of a past period it handed back, now closed.
    @available(iOS 15.0, macOS 12.0, *)
    private func askSheet(
        _ storeProduct: Any, productId: String, tappedBy: String?, paywallId: String?, variantId: String?
    ) async -> (result: PurchaseResult, lapsed: String?) {
        let product = storeProduct as? StoreKit.Product
        // Written before the sheet opens: if the app dies before the result comes back, the
        // redelivered transaction is still recognised as this new sale.
        let before = ledger.beforeSheet(productId)
        // Erased while the product was looked up.
        let distinctId = ledger.wasForgotten(tappedBy) ? transactionEmitter?.distinctId() : tappedBy
        guard let attempt = ledger.recordIntent(
            productId, distinctId: distinctId, paywallId: paywallId, variantId: variantId
        ) else {
            let error = PurchaseErrorFactory.create(
                PurchaseErrorCode.purchaseFailed, message: "The purchase could not be saved on the device."
            )
            transactionEmitter?.emitTransactionFailed(productId: productId, error: "intent_not_saved", paywallId: paywallId)
            return (PurchaseResult(success: false, error: error), nil)
        }

        // Perform StoreKit purchase
        let transaction: any VerifiedTransaction
        let jwsRepresentation: String
        do {
            guard let outcome = try await storeSheet(storeProduct, distinctId),
                  let verified = outcome.transaction as? any VerifiedTransaction else {
                ledger.markFailed(productId, attempt)
                let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "No transaction returned.")
                transactionEmitter?.emitTransactionFailed(productId: productId, error: "no_transaction_returned", paywallId: paywallId)
                return (PurchaseResult(success: false, error: error), nil)
            }
            transaction = verified
            jwsRepresentation = outcome.jws
        } catch let purchaseError as PurchaseError {
            return (failed(purchaseError, productId: productId, paywallId: paywallId, attempt: attempt), nil)
        } catch {
            let err = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: error.localizedDescription)
            return (failed(err, productId: productId, paywallId: paywallId, attempt: attempt), nil)
        }

        let purchase = Purchase(
            productId: productId,
            transactionId: String(transaction.id),
            transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
            receipt: jwsRepresentation,
            platform: .ios
        )

        let sale = SaleFacts(transaction: transaction, storeProduct: product, cached: getProduct(productId))
        let wasErased = ledger.wasForgotten(distinctId)
        if transaction.isConsumable, transaction.ownershipType == .purchased {
            ledger.owe(sale.transactionId, productId: productId, purchaseDate: transaction.purchaseDate)
        }
        // Recording the event is local, so the buyer does not wait for the network here.
        let isNewSale = await settleSheet(
            transaction, sale, distinctId: distinctId, wasErased: wasErased, paywallId: paywallId,
            variantId: variantId, before: before
        )
        if !isNewSale { ledger.closeAttempt(productId, attempt) }
        // The store hands back a consumable still open in place of a new one. Approved while this
        // sheet was open, or never taken by its buyer, it is the answer to it.
        if transaction.isConsumable, before.delivered.contains(sale.transactionId) {
            let error = PurchaseErrorFactory.create(
                PurchaseErrorCode.purchaseFailed, message: "The store returned a purchase already delivered; try again."
            )
            return (failed(error, productId: productId, paywallId: paywallId, attempt: attempt), nil)
        }

        var result = PurchaseResult(success: true, purchase: purchase)
        result.restored = !isNewSale
        guard await isLapsed(transaction, before: before) else { return (result, nil) }
        // Recorded before it is finished, whoever sold it: open, it blocks every new purchase.
        guard transaction.ownershipType != .purchased || ledger.wasEmitted(sale.transactionId) else {
            let error = PurchaseErrorFactory.create(
                PurchaseErrorCode.purchaseFailed, message: "The store returned an expired period; try again."
            )
            return (failed(error, productId: productId, paywallId: paywallId, attempt: attempt), nil)
        }
        await StoreKitManager.shared.finishOnce(transaction)
        return (result, sale.transactionId)
    }

    /// A period surely from before this tap, expired and giving no access. By the expiry alone it
    /// could be someone in the billing grace period, or a wrong device clock: the store decides.
    @available(iOS 15.0, macOS 12.0, *)
    private func isLapsed(_ transaction: any VerifiedTransaction, before: PurchaseLedger.BeforeSheet) async -> Bool {
        guard !transaction.isConsumable, let expiresAt = transaction.expirationDate, expiresAt < Date(),
              transaction.isRenewal || before.recorded.contains(String(transaction.id))
              || transaction.signedDate.timeIntervalSince(transaction.purchaseDate) > Self.newPurchaseSeconds
        else { return false }
        let active = DeadlineBox<[(transaction: Any, jws: String)]>()
        let read = storeEntitlements
        await withDeadline(timeoutMs: storeTimeoutMs) { active.value = await read() }
        guard let entitlements = active.value else { return false }
        return !entitlements.contains {
            ($0.transaction as? any VerifiedTransaction)?.originalID == transaction.originalID
        }
    }

    /// Records what the sheet returned. `false` when it is not a new sale: who already has the
    /// product gets the current renewal or the earlier purchase, and that does not count for
    /// the paywall.
    @available(iOS 15.0, macOS 12.0, *)
    private func settleSheet(
        _ transaction: any VerifiedTransaction,
        _ facts: SaleFacts,
        distinctId: String?,
        wasErased: Bool,
        paywallId: String?,
        variantId: String?,
        before: PurchaseLedger.BeforeSheet
    ) async -> Bool {
        // Access shared by a family is not a sale. Not started here, so left open for the app.
        guard transaction.ownershipType == .purchased else { return false }
        let finish: () async -> Void = { await StoreKitManager.shared.finishOnce(transaction) }
        var sale = facts
        var owner = distinctId
        let token = transaction.appAccountToken
        // The sheet sends the token of who taps: under another one it was bought before.
        let hasOtherToken = token != nil && token != PurchaseLedger.accountToken(for: distinctId)
        // Of nobody known here: recorded, but not taken as an answer to a purchase. Finished only
        // when started here, or a consumable: while open, the store returns it in place of a new one.
        func settleOther(isOurs: Bool) async {
            if transaction.isRenewal { sale.kind = "renewed" }
            sale.distinctId = wasErased ? nil : distinctId
            sale.isOtherAccount = true
            await settle(sale, paywallId: nil, variantId: nil, finish: isOurs || transaction.isConsumable ? finish : {})
        }
        let isOfErased = ledger.isErased(
            productId: sale.productId, purchaseDate: transaction.purchaseDate, token: token
        )
        if hasOtherToken {
            let buyer = self.buyer(of: token)
            if buyer == nil, !isRecordedSale(sale.transactionId) {
                await settleOther(isOurs: isOfErased)
                return false
            }
            owner = buyer ?? distinctId
        }

        let age = transaction.signedDate.timeIntervalSince(transaction.purchaseDate)
        // `deleteUserData()` with the sheet open: nothing goes out under the erased name.
        if wasErased, owner == distinctId {
            let mayBeOld = age > Self.newPurchaseSeconds && !transaction.isRenewal
                && !before.recorded.contains(sale.transactionId)
            if mayBeOld, !(await isStillOpen(transaction.id)) { return false }
            await settleOther(isOurs: true)
            return false
        }

        if transaction.isRenewal || before.recorded.contains(sale.transactionId) {
            if transaction.isRenewal { sale.kind = "renewed" }
            await settleDirect(sale, distinctId: owner, paywallId: nil, variantId: nil, finish: finish)
            return false
        }

        if age > Self.newPurchaseSeconds {
            // An earlier purchase, never recorded: with a trace of ours it is a sale that got lost.
            if let lost = ledger.earlierIntent(
                productId: sale.productId, purchaseDate: transaction.purchaseDate, accountToken: token, before: before
            ) {
                markSold(transaction)
                await settleDirect(
                    sale, distinctId: lost.distinctId ?? owner, paywallId: lost.paywallId, variantId: lost.variantId,
                    finish: finish
                )
                return !hasOtherToken
            }
            var isOpen = ledger.isOwned(sale.transactionId)
            if !isOpen { isOpen = await isStillOpen(transaction.id) }
            guard isOpen else { return false }
            if isOfErased {
                await settleOther(isOurs: true)
                return false
            }
            if hasOtherToken {
                await settleDirect(sale, distinctId: owner, paywallId: nil, variantId: nil, finish: finish)
                return false
            }
        }

        markSold(transaction)
        await settleDirect(sale, distinctId: owner, paywallId: paywallId, variantId: variantId, finish: finish)
        return true
    }

    @available(iOS 15.0, macOS 12.0, *)
    private func markSold(_ transaction: any VerifiedTransaction) {
        guard !transaction.isConsumable else { return }
        ledger.markSold(subscription: String(transaction.originalID))
    }

    /// In doubt it is open, and so a sale.
    private func isStillOpen(_ transactionId: UInt64) async -> Bool {
        let box = DeadlineBox<Bool>()
        let isOpenInStore = isOpenInStore
        await withDeadline(timeoutMs: Self.catalogTimeoutMs) {
            box.value = await isOpenInStore(transactionId)
        }
        return box.value ?? true
    }
    #endif

    /// Pending is neither a failure nor a cancellation: no event, and the purchase stays open.
    /// `attempt`: the one of the sheet that answered, which a newer tap may have replaced.
    func failed(
        _ error: PurchaseError, productId: String, paywallId: String?, attempt: PurchaseLedger.Intent? = nil
    ) -> PurchaseResult {
        if error.code == PurchaseErrorCode.pendingPurchase {
            ledger.markPending(productId, attempt)
            return PurchaseResult(success: false, pending: true)
        }
        ledger.markFailed(productId, attempt)
        transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: paywallId)
        return PurchaseResult(success: false, error: error)
    }

    // MARK: - Settlement

    /// The user of this device that bought under `token`; `nil` when it is of nobody known here.
    private func buyer(of token: UUID?) -> String? {
        guard let token else { return nil }
        let current = transactionEmitter?.distinctId()
        if [current, anonId()].contains(where: { PurchaseLedger.accountToken(for: $0) == token }) { return current }
        return ledger.buyer(of: token)
    }

    /// Started here and already sent under its buyer: a later refund is not of another account.
    private func isRecordedSale(_ transactionId: String) -> Bool {
        ledger.isOwned(transactionId) && ledger.wasEmitted(transactionId)
    }

    /// The sale `purchase()` just got back from the store.
    func settleDirect(
        _ sale: SaleFacts,
        distinctId: String?,
        paywallId: String?,
        variantId: String?,
        finish: () async -> Void
    ) async {
        var sale = sale
        sale.distinctId = distinctId
        ledger.markOwned(sale.transactionId)
        if await settle(sale, paywallId: paywallId, variantId: variantId, finish: finish) {
            ledger.clearIntent(sale.productId)
        }
    }

    /// Record → mark → finish, in that order: a process killed in between gets the
    /// transaction redelivered. `false` when the event is not safe yet.
    @discardableResult
    func settle(
        _ sale: SaleFacts,
        paywallId: String?,
        variantId: String?,
        finish: () async -> Void
    ) async -> Bool {
        // A refund or cancellation shares the id of the sale it undoes.
        let undoes = sale.kind.flatMap { $0 == "renewed" ? nil : $0 }
        let key = ledgerKey(sale.kind, sale.transactionId)
        for _ in 0..<Self.settleChecks where !ledger.wasEmitted(key) {
            guard ledger.claim(key) else {
                // The listener and the sheet may deliver it together: wait for who is recording it.
                // In its own task: a cancelled caller would not wait at all.
                await Task<Void, Never> { try? await Task.sleep(nanoseconds: 20_000_000) }.value
                continue
            }
            let sent = await transactionEmitter?.emitSale(sale, paywallId: paywallId, variantId: variantId) ?? false
            guard sent else {
                ledger.release(key)
                return false
            }
            ledger.markEmitted(key)
            onSaleSettled?(undoes == nil && !sale.isLapsed)
            break
        }
        guard ledger.wasEmitted(key) else { return false }
        await finish()
        return true
    }

    private func ledgerKey(_ kind: String?, _ transactionId: String) -> String {
        guard let kind, kind != "renewed" else { return transactionId }
        return "\(kind):\(transactionId)"
    }

    func migrateLegacyValidations() async {
        #if canImport(StoreKit)
        guard #available(iOS 15.0, macOS 12.0, *) else { return }
        await LegacyValidationMigration.run(
            queue: retryQueue, ledger: ledger, confirmed: { await self.confirmed($0) }
        ) { sale in
            await transactionEmitter?.emitSale(sale, paywallId: nil, variantId: nil) ?? false
        }
        #endif
    }

    #if canImport(StoreKit)
    @available(iOS 15.0, macOS 12.0, *)
    private func confirmed(_ transactionId: String) async -> IncomingTransaction? {
        let box = DeadlineBox<Any>()
        let lookup = storeTransaction
        await withDeadline(timeoutMs: Self.catalogTimeoutMs) { box.value = await lookup(transactionId) }
        guard let transaction = box.value as? any VerifiedTransaction else { return nil }
        return incoming(transaction, type: .renewed)
    }

    private func handle(_ update: TransactionUpdate) async {
        guard #available(iOS 15.0, macOS 12.0, *), let transaction = update.transaction else { return }
        await process(incoming(transaction, type: update.updateType))
    }

    @available(iOS 15.0, macOS 12.0, *)
    func incoming<T: VerifiedTransaction>(_ transaction: T, type: TransactionUpdateType) -> IncomingTransaction {
        let productId = transaction.productID
        return IncomingTransaction(
            productId: productId,
            transactionId: String(transaction.id),
            type: type,
            purchaseDate: transaction.purchaseDate,
            isPurchase: transaction.isPurchase,
            facts: { [weak self] in
                let storeProduct = await self?.catalogProduct(productId)
                return SaleFacts(
                    transaction: transaction, storeProduct: storeProduct, cached: self?.getProduct(productId)
                )
            },
            finish: { await StoreKitManager.shared.finishOnce(transaction) },
            isOwnPurchase: transaction.ownershipType == .purchased,
            appAccountToken: transaction.appAccountToken,
            isUnexplained: transaction.isUnexplained,
            isConsumable: transaction.isConsumable,
            isRenewal: transaction.isRenewal,
            originalId: String(transaction.originalID)
        )
    }

    @available(iOS 15.0, macOS 12.0, *)
    private func lookUp(_ productId: String, timeoutMs: Int) async throws -> Any? {
        let box = DeadlineBox<Result<[Any], Error>>()
        let lookup = productLookup
        await withDeadline(timeoutMs: timeoutMs) {
            do {
                box.value = .success(try await lookup(productId))
            } catch {
                box.value = .failure(error)
            }
        }
        guard let result = box.value else {
            throw PurchaseErrorFactory.create(PurchaseErrorCode.storeError, message: "The store did not answer in time.")
        }
        return try result.get().first
    }

    /// The catalog only completes what the transaction lacks: never worth a long wait.
    @available(iOS 15.0, macOS 12.0, *)
    func catalogProduct(_ productId: String) async -> StoreKit.Product? {
        (try? await lookUp(productId, timeoutMs: Self.catalogTimeoutMs)) as? StoreKit.Product
    }

    /// The SDK only finishes what it started and the renewals of what it sold; the rest is
    /// recorded once and stays open for the app.
    func process(_ update: IncomingTransaction) async {
        // A sale from the old queue must be recorded before its redelivery is looked at.
        await legacyMigration?.value
        guard update.isOwnPurchase else { return }

        let emitted = ledger.wasEmitted(update.transactionId)
        // The open purchase is looked at first: it may arrive already expired or refunded.
        // Taken before any `await`, so a second delivery cannot answer it too.
        let intent = reserveIntent(for: update)
        let buyer = self.buyer(of: update.appAccountToken)
        // Another device of the same Apple ID, another SDK with its own token, or a user erased
        // since. It still goes out: the server links the sale of the webhook to the user through it.
        let isOfErased = update.isPurchase && ledger.isErased(
            productId: update.productId, purchaseDate: update.purchaseDate, token: update.appAccountToken
        )
        let isOfNobodyHere = update.appAccountToken != nil ? buyer == nil : isOfErased
        let isOtherAccount = isOfNobodyHere && intent == nil && !isRecordedSale(update.transactionId)
        if intent != nil { markStarted(update) }
        if update.isConsumable, update.type == .renewed, intent != nil || isOfErased {
            ledger.owe(update.transactionId, productId: update.productId, purchaseDate: update.purchaseDate)
        }
        if update.type == .refunded { ledger.dropOwed(update.transactionId) }
        let isOurRenewal = update.isRenewal && update.originalId.map(ledger.hasSold(subscription:)) == true
        let finish = isOfErased || isOurRenewal || ledger.isOwned(update.transactionId) ? update.finish : {}

        // Died between recording and forgetting the purchase: it is not open anymore.
        if emitted, intent != nil { ledger.clearIntent(update.productId) }

        // Redelivered and already recorded: nothing to look up.
        if emitted || intent == nil, ledger.wasEmitted(ledgerKey(update.type.rawValue, update.transactionId)) {
            await finish()
            return
        }

        if !emitted, intent != nil || (update.type == .renewed && update.isPurchase) {
            var sale = await update.facts()
            sale.distinctId = intent?.distinctId ?? buyer
            sale.isOtherAccount = isOtherAccount
            let finishSale = update.type == .renewed ? finish : {}
            guard await settle(sale, paywallId: intent?.paywallId, variantId: intent?.variantId, finish: finishSale)
            else {
                ledger.releaseIntent(update.transactionId)
                return
            }
            if let intent {
                ledger.clearIntent(update.productId)
                // The open paywall may be of another product or user: it is delivered when it says so.
                if update.isConsumable {
                    awaitReceipt(update.productId, by: intent.distinctId, update.transactionId)
                }
                currentApprovalObservers().forEach { $0(update.productId, intent.distinctId) }
            }
            if update.type == .renewed { return }
        }

        var facts = await update.facts()
        facts.kind = update.type.rawValue
        facts.distinctId = buyer
        facts.isOtherAccount = isOtherAccount
        await settle(facts, paywallId: nil, variantId: nil, finish: finish)
    }

    private func markStarted(_ transaction: IncomingTransaction) {
        ledger.markOwned(transaction.transactionId)
        if !transaction.isConsumable, let originalId = transaction.originalId {
            ledger.markSold(subscription: originalId)
        }
    }

    /// A renewal never answers a purchase the user started. When the store does not say what it
    /// is, an open purchase of ours close to it does.
    private func reserveIntent(for transaction: IncomingTransaction) -> PurchaseLedger.Intent? {
        guard transaction.isPurchase || transaction.isUnexplained else { return nil }
        return ledger.reserveIntent(
            productId: transaction.productId,
            purchaseDate: transaction.purchaseDate,
            accountToken: transaction.appAccountToken,
            transactionId: transaction.transactionId,
            mayBeRenewal: !transaction.isPurchase
        )
    }

    /// An active entitlement seen by `restore()`: only an open purchase of ours is emitted
    /// there; a transaction without its event is left for `Transaction.updates`.
    func settleRestored(_ transaction: IncomingTransaction) async {
        guard transaction.isOwnPurchase else { return }
        let id = transaction.transactionId
        if let intent = reserveIntent(for: transaction) {
            markStarted(transaction)
            if ledger.wasEmitted(id) {
                ledger.clearIntent(transaction.productId)
                await transaction.finish()
                return
            }
            var sale = await transaction.facts()
            sale.distinctId = intent.distinctId
            if await settle(sale, paywallId: intent.paywallId, variantId: intent.variantId, finish: transaction.finish) {
                ledger.clearIntent(transaction.productId)
            } else {
                ledger.releaseIntent(id)
            }
        } else if ledger.wasEmitted(id), ledger.isOwned(id) {
            await transaction.finish()
        }
    }
    #endif

    // MARK: - Restore

    /// Restores from the active StoreKit transactions, which are already verified.
    public func restore(distinctId: String?) async -> [Purchase] {
        if let mode = testMode(), mode.isActive { return mode.purchases.map { Self.simulated($0.productId) } }
        return await restoreEntitlements().map { $0.purchase }
    }

    /// Restore asked on a paywall that sells `storeIds`.
    func restoresAccess(on storeIds: Set<String>) async -> Bool {
        await restoreEntitlements().contains {
            Self.countsAsRestored($0.purchase.productId, isSubscription: $0.isSubscription, on: storeIds)
        }
    }

    /// Any active subscription, even of a plan sold elsewhere; a one-time purchase only when
    /// this paywall sells it.
    static func countsAsRestored(_ productId: String, isSubscription: Bool, on storeIds: Set<String>) -> Bool {
        isSubscription || storeIds.contains(productId)
    }

    private func restoreEntitlements() async -> [(purchase: Purchase, isSubscription: Bool)] {
        #if canImport(StoreKit)
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }
        await legacyMigration?.value

        let active = DeadlineBox<[(transaction: Any, jws: String)]>()
        let read = storeEntitlements
        await withDeadline(timeoutMs: storeTimeoutMs) { active.value = await read() }

        var restored: [(purchase: Purchase, isSubscription: Bool)] = []
        for entitlement in active.value ?? [] {
            guard let transaction = entitlement.transaction as? any VerifiedTransaction else { continue }
            await settleRestored(incoming(transaction, type: .renewed))
            let purchase = Purchase(
                productId: transaction.productID,
                transactionId: String(transaction.id),
                transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
                receipt: entitlement.jws,
                platform: .ios
            )
            let productType = (transaction as? StoreKit.Transaction)?.productType
            restored.append((purchase: purchase, isSubscription: productType == .autoRenewable))
        }
        return restored
        #else
        return []
        #endif
    }

    // MARK: - Server Product Fetching

    private func fetchServerProducts(productIds: [String]) async throws -> [ServerProductInfo] {
        let data = try await apiClient.getOfferings(ids: productIds)
        let decoder = JSONDecoder()

        // Primary: { data: { offerings: [{ products: [...] }] } }
        struct OfferingItem: Decodable {
            let products: [ServerProductInfo]?
        }
        struct OfferingsInner: Decodable {
            let offerings: [OfferingItem]
        }
        struct OfferingsEnvelope: Decodable {
            let data: OfferingsInner
        }
        if let envelope = try? decoder.decode(OfferingsEnvelope.self, from: data) {
            return envelope.data.offerings.flatMap { $0.products ?? [] }
        }

        // Fallback: { data: [...] } flat product array
        struct FlatEnvelope: Decodable {
            let data: [ServerProductInfo]
        }
        if let flat = try? decoder.decode(FlatEnvelope.self, from: data) {
            return flat.data
        }

        // Legacy: { products: [...] } or { data: [...] } at top level
        struct LegacyWrapper: Decodable {
            let products: [ServerProductInfo]?
            let data: [ServerProductInfo]?
        }
        if let legacy = try? decoder.decode(LegacyWrapper.self, from: data) {
            return legacy.products ?? legacy.data ?? []
        }

        // Last resort: direct array
        if let products = try? decoder.decode([ServerProductInfo].self, from: data) {
            return products
        }

        return []
    }

    // MARK: - Product Building

    #if canImport(StoreKit)
    @available(iOS 15.0, macOS 12.0, *)
    private func buildProductFromStoreKit(_ storeProduct: StoreKit.Product) -> Product {
        let priceValue = NSDecimalNumber(decimal: storeProduct.price).doubleValue
        let currency = storeProduct.priceFormatStyle.currencyCode
        let localizedPrice = storeProduct.displayPrice

        var subscriptionPeriod: String?
        var trialDays: Int?
        var freeTrialPeriod: String?
        var pricePerMonth: String?
        var pricePerWeek: String?
        var pricePerDay: String?

        if let sub = storeProduct.subscription {
            subscriptionPeriod = isoFromSubscriptionPeriod(sub.subscriptionPeriod)

            if let intro = sub.introductoryOffer, intro.paymentMode == .freeTrial {
                let days = daysFromSubscriptionPeriod(intro.period)
                trialDays = days
                freeTrialPeriod = ProductFormatter.formatTrialDays(days)
            }

            if let period = subscriptionPeriod {
                let prices = ProductFormatter.calculatePerPeriodPrices(
                    priceValue: priceValue,
                    period: period,
                    currency: currency
                )
                pricePerMonth = prices.pricePerMonth
                pricePerWeek = prices.pricePerWeek
                pricePerDay = prices.pricePerDay
            }
        }

        let productType = ProductFormatter.mapProductType(storeProduct.type.rawValue)

        return Product(
            productId: storeProduct.id,
            title: storeProduct.displayName,
            description: storeProduct.description,
            price: String(format: "%.2f", priceValue),
            priceValue: priceValue,
            currency: currency,
            localizedPrice: localizedPrice,
            type: productType,
            subscriptionPeriod: subscriptionPeriod,
            freeTrialPeriod: freeTrialPeriod,
            trialDays: trialDays,
            pricePerMonth: pricePerMonth,
            pricePerWeek: pricePerWeek,
            pricePerDay: pricePerDay
        )
    }

    @available(iOS 15.0, macOS 12.0, *)
    private func isoFromSubscriptionPeriod(_ period: StoreKit.Product.SubscriptionPeriod) -> String {
        switch period.unit {
        case .day: return "P\(period.value)D"
        case .week: return "P\(period.value)W"
        case .month: return "P\(period.value)M"
        case .year: return "P\(period.value)Y"
        @unknown default: return "P1M"
        }
    }

    @available(iOS 15.0, macOS 12.0, *)
    private func daysFromSubscriptionPeriod(_ period: StoreKit.Product.SubscriptionPeriod) -> Int {
        let iso = isoFromSubscriptionPeriod(period)
        return ProductFormatter.periodToDays(iso) ?? 0
    }
    #endif

    private func enrich(product: Product, with serverProducts: [ServerProductInfo]) -> Product {
        guard let serverProduct = serverProducts.first(where: { $0.storeProductId == product.productId }) else {
            return product
        }

        var enriched = product

        // Use server trial days if not already set
        if enriched.trialDays == nil, let trialDays = serverProduct.trialDays {
            enriched.trialDays = trialDays
            enriched.freeTrialPeriod = ProductFormatter.formatTrialDays(trialDays)
        }

        // Use server billing period if subscription period is missing
        if enriched.subscriptionPeriod == nil, let billingPeriod = serverProduct.billingPeriod {
            enriched.subscriptionPeriod = billingPeriod
        }

        return enriched
    }

    private func log(_ message: String) {
        guard debug else { return }
        print("[Paywallo:IAP] \(message)")
    }
}
