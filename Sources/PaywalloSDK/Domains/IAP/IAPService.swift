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
    /// `productsCache` and `purchaseInFlight` are reached from any thread: under `stateLock`.
    private let stateLock = NSLock()
    private var productsCache: [String: Product] = [:]
    private var purchaseInFlight = false
    private var debug: Bool
    private(set) var transactionEmitter: TransactionEmitter?
    let ledger: PurchaseLedger
    private let retryQueue: PendingRetry
    private(set) var legacyMigration: Task<Void, Never>?
    private let observerLock = NSLock()
    private var approvalObservers: [UUID: (String) -> Void] = [:]
    /// Every recorded sale, renewal or refund: the cached subscription status is stale.
    var onSaleSettled: (() -> Void)?

    private static let catalogTimeoutMs = 2000

    // Max retry attempts for loadProducts server enrichment
    private let maxLoadAttempts = 3
    private let loadRetryDelays: [UInt64] = [250_000_000, 500_000_000, 1_000_000_000] // ns

    public convenience init(apiClient: ApiClient, debug: Bool = false) {
        self.init(apiClient: apiClient, debug: debug, ledger: .shared, retryQueue: .shared)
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
        let queue = retryQueue
        let batcher = EventBatcher()
        batcher.initialize(
            post: { url, body, label, priority in
                await api.postWithQueue(url: url, payload: body, label: label, priority: priority)
            },
            contextProvider: { api.getEventContext() },
            debug: debug
        )
        batcher.setDurablePost { url, body, label in
            await api.postDurably(url: url, payload: body, label: label, queue: queue)
        }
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

    /// Called with the store product id when a purchase that was pending gets approved.
    /// Returns an unsubscribe closure.
    func onPurchaseApproved(_ observer: @escaping (String) -> Void) -> () -> Void {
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

    private func beginPurchase() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !purchaseInFlight else { return false }
        purchaseInFlight = true
        return true
    }

    private func endPurchase() {
        stateLock.lock()
        defer { stateLock.unlock() }
        purchaseInFlight = false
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

    private func currentApprovalObservers() -> [(String) -> Void] {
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
    /// approval arrives later through `Transaction.updates`.
    public func purchase(
        productId: String,
        distinctId: String?,
        placement: String? = nil,
        variantKey: String? = nil
    ) async -> PurchaseResult {
        await purchase(productId: productId, distinctId: distinctId, paywallId: placement, variantId: variantKey)
    }

    func purchase(productId: String, distinctId: String?, paywallId: String?, variantId: String?) async -> PurchaseResult {
        guard beginPurchase() else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "A purchase is already in progress.")
            return PurchaseResult(success: false, error: error)
        }

        defer { endPurchase() }
        transactionEmitter?.emitCheckoutStarted(productId: productId)

        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            return await performStoreKitPurchase(productId: productId, distinctId: distinctId, paywallId: paywallId, variantId: variantId)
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
        productId: String,
        distinctId: String?,
        paywallId: String?,
        variantId: String?
    ) async -> PurchaseResult {
        // Find StoreKit product
        let storeProducts: [StoreKit.Product]
        do {
            storeProducts = try await StoreKitManager.shared.getProducts(productIds: [productId])
        } catch {
            let purchaseError = PurchaseErrorFactory.create(PurchaseErrorCode.storeError, message: error.localizedDescription)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: error.localizedDescription, paywallId: paywallId)
            return PurchaseResult(success: false, error: purchaseError)
        }

        guard let storeProduct = storeProducts.first else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.productNotFound)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: "product_not_found", paywallId: paywallId)
            return PurchaseResult(success: false, error: error)
        }

        // Written before the sheet opens: if the app dies before the result comes back, the
        // redelivered transaction is still recognised as this new sale.
        ledger.recordIntent(productId, distinctId: distinctId, paywallId: paywallId, variantId: variantId)

        // Perform StoreKit purchase
        let transaction: StoreKit.Transaction
        let jwsRepresentation: String
        do {
            guard let outcome = try await StoreKitManager.shared.purchase(storeProduct, distinctId: distinctId) else {
                ledger.clearAttempt(productId)
                let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "No transaction returned.")
                transactionEmitter?.emitTransactionFailed(productId: productId, error: "no_transaction_returned", paywallId: paywallId)
                return PurchaseResult(success: false, error: error)
            }
            transaction = outcome.transaction
            jwsRepresentation = outcome.jwsRepresentation
        } catch let purchaseError as PurchaseError {
            return failed(purchaseError, productId: productId, paywallId: paywallId)
        } catch {
            let err = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: error.localizedDescription)
            return failed(err, productId: productId, paywallId: paywallId)
        }

        let purchase = Purchase(
            productId: productId,
            transactionId: String(transaction.id),
            transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
            receipt: jwsRepresentation,
            platform: .ios
        )

        var sale = SaleFacts(transaction: transaction, storeProduct: storeProduct, cached: getProduct(productId))
        sale.distinctId = distinctId
        // Recording the event is local, so the buyer does not wait for the network here.
        let recorded = await settle(sale, paywallId: paywallId, variantId: variantId) {
            await StoreKitManager.shared.finishTransaction(transaction)
        }
        if recorded { ledger.clearIntent(productId) }

        return PurchaseResult(success: true, purchase: purchase)
    }
    #endif

    /// Pending is neither a failure nor a cancellation: no event, and the purchase stays open.
    func failed(_ error: PurchaseError, productId: String, paywallId: String?) -> PurchaseResult {
        if error.code == PurchaseErrorCode.pendingPurchase {
            ledger.markPending(productId)
            return PurchaseResult(success: false, pending: true)
        }
        ledger.clearAttempt(productId)
        transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: paywallId)
        return PurchaseResult(success: false, error: error)
    }

    // MARK: - Settlement

    /// Record → mark → finish, in that order: a process killed in between gets the
    /// transaction redelivered. `false` when the event is not safe yet.
    @discardableResult
    func settle(
        _ sale: SaleFacts,
        paywallId: String?,
        variantId: String?,
        finish: () async -> Void
    ) async -> Bool {
        if ledger.claim(sale.transactionId) {
            let sent = await transactionEmitter?.emitSale(sale, paywallId: paywallId, variantId: variantId) ?? false
            guard sent else {
                ledger.release(sale.transactionId)
                return false
            }
            ledger.markEmitted(sale.transactionId)
            onSaleSettled?()
        }
        guard ledger.wasEmitted(sale.transactionId) else { return false }
        await finish()
        return true
    }

    func migrateLegacyValidations() async {
        await LegacyValidationMigration.run(queue: retryQueue, ledger: ledger) { sale in
            await transactionEmitter?.emitSale(sale, paywallId: nil, variantId: nil) ?? false
        }
    }

    #if canImport(StoreKit)
    private func handle(_ update: TransactionUpdate) async {
        guard #available(iOS 15.0, macOS 12.0, *), let transaction = update.transaction else { return }
        var isPurchase = transaction.originalID == transaction.id
        if #available(iOS 17.0, macOS 14.0, *) {
            isPurchase = isPurchase || transaction.reason == .purchase
        }
        await process(IncomingTransaction(
            productId: update.productId,
            transactionId: update.transactionId,
            type: update.updateType,
            purchaseDate: update.transactionDate,
            isPurchase: isPurchase,
            facts: { [weak self] in
                let storeProduct = await self?.catalogProduct(update.productId)
                return SaleFacts(
                    transaction: transaction, storeProduct: storeProduct, cached: self?.getProduct(update.productId)
                )
            },
            finish: { await StoreKitManager.shared.finishTransaction(transaction) }
        ))
    }

    /// The catalog only completes what the transaction lacks: never worth a long wait.
    @available(iOS 15.0, macOS 12.0, *)
    private func catalogProduct(_ productId: String) async -> StoreKit.Product? {
        let box = DeadlineBox<StoreKit.Product>()
        await withDeadline(timeoutMs: Self.catalogTimeoutMs) {
            box.value = try? await StoreKitManager.shared.getProducts(productIds: [productId]).first
        }
        return box.value
    }

    func process(_ update: IncomingTransaction) async {
        // A sale from the old queue must be recorded before its redelivery is looked at.
        await legacyMigration?.value

        let emitted = ledger.wasEmitted(update.transactionId)
        // The open purchase is looked at first: it may arrive already expired or refunded.
        let intent = ledger.intent(productId: update.productId, purchaseDate: update.purchaseDate)

        // Died between recording and forgetting the purchase: it is not open anymore.
        if emitted, intent != nil { ledger.clearIntent(update.productId) }

        if !emitted, intent != nil || (update.type == .renewed && update.isPurchase) {
            var sale = await update.facts()
            sale.distinctId = intent?.distinctId
            let finish = update.type == .renewed ? update.finish : {}
            guard await settle(sale, paywallId: intent?.paywallId, variantId: intent?.variantId, finish: finish)
            else { return }
            if intent != nil {
                ledger.clearIntent(update.productId)
                currentApprovalObservers().forEach { $0(update.productId) }
            }
            if update.type == .renewed { return }
        }

        var facts = await update.facts()
        facts.kind = update.type.rawValue
        if update.type == .renewed {
            await settle(facts, paywallId: nil, variantId: nil, finish: update.finish)
            return
        }
        // Refunded or canceled: recorded durably, then finished so it is not redelivered.
        let sent = await transactionEmitter?.emitSale(facts, paywallId: nil, variantId: nil) ?? false
        guard sent else { return }
        onSaleSettled?()
        await update.finish()
    }
    #endif

    // MARK: - Restore

    /// Restores from the active StoreKit transactions, which are already verified. Only a
    /// purchase of ours that never produced its event is emitted here.
    public func restore(distinctId: String?) async -> [Purchase] {
        #if canImport(StoreKit)
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }
        await legacyMigration?.value

        var restored: [Purchase] = []
        for entitlement in await StoreKitManager.shared.getActiveEntitlements() {
            let transaction = entitlement.transaction
            let finish = { await StoreKitManager.shared.finishTransaction(transaction) }
            // Only an open purchase of ours is emitted here; a transaction without its event
            // is left unfinished for `Transaction.updates`.
            if let intent = ledger.intent(productId: transaction.productID, purchaseDate: transaction.purchaseDate) {
                let storeProduct = await catalogProduct(transaction.productID)
                var sale = SaleFacts(
                    transaction: transaction, storeProduct: storeProduct, cached: getProduct(transaction.productID)
                )
                sale.distinctId = intent.distinctId
                if await settle(sale, paywallId: intent.paywallId, variantId: intent.variantId, finish: finish) {
                    ledger.clearIntent(transaction.productID)
                }
            } else if ledger.wasEmitted(String(transaction.id)) {
                await finish()
            }
            restored.append(Purchase(
                productId: transaction.productID,
                transactionId: String(transaction.id),
                transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
                receipt: entitlement.jwsRepresentation,
                platform: .ios
            ))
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
