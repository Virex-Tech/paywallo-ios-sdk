import Foundation

#if canImport(StoreKit)
import StoreKit
#endif

// MARK: - IAPService

/// Unused since 2.11.3: a purchase no longer waits for the server's opinion of the receipt.
@available(*, deprecated, message: "The SDK no longer validates receipts with the server.")
public enum ValidationFailureKind {
    case network
    case server4xx
}

public final class IAPService: @unchecked Sendable {
    private let apiClient: ApiClient
    private var productsCache: [String: Product] = [:]
    private var purchaseInFlight = false
    private var debug: Bool
    private var transactionEmitter: TransactionEmitter?

    // Max retry attempts for loadProducts server enrichment
    private let maxLoadAttempts = 3
    private let loadRetryDelays: [UInt64] = [250_000_000, 500_000_000, 1_000_000_000] // ns

    public init(apiClient: ApiClient, debug: Bool = false) {
        self.apiClient = apiClient
        self.debug = debug
    }

    /// Inject a TransactionEmitter after init (avoids circular deps at construction time).
    ///
    /// Also starts the `Transaction.updates` listener: without an emitter the listener
    /// has nothing to feed, and without the listener `transaction {renewed}` never ships —
    /// which also makes the SKAN `Retained` milestone unreachable and hides refunds and
    /// cancellations from the server.
    public func setTransactionEmitter(_ emitter: TransactionEmitter) {
        self.transactionEmitter = emitter
        startTransactionListener()
    }

    /// A product already loaded by `loadProducts`, if any.
    public func getProduct(_ productId: String) -> Product? {
        productsCache[productId]
    }

    private func startTransactionListener() {
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            StoreKitManager.shared.configure(
                onTransactionUpdate: { [weak self] update in
                    guard let self = self, let ticket = self.report(update) else { return }
                    Task { await self.close(update, ticket) }
                },
                debug: debug
            )
        }
        #endif
    }

    /// The ticket of the sale that left; nil when the update is not a sale, or nobody is identified.
    func report(_ update: TransactionUpdate) -> SaleTicket? {
        guard let emitter = transactionEmitter else { return nil }
        let isSale = update.updateType == .renewed, person = emitter.currentPerson()
        let ticket = SaleTicket(buyer: person)
        SaleTicket.current.withValue(isSale ? ticket : nil) {
            emitter.emitTransactionUpdate(
                type: isSale && update.price.isFreeTrial ? "trial_started" : update.updateType.rawValue,
                productId: update.productId,
                transactionId: update.transactionId,
                amount: update.price.amount,
                currency: update.price.currency
            )
        }
        return isSale && person != nil ? ticket : nil
    }

    /// As in `settle`. Left open, StoreKit would hand the sale over on every launch, and the server
    /// forgets an event id after 90 days: the same purchase would become another conversion.
    func close(_ update: TransactionUpdate, _ ticket: SaleTicket) async {
        guard let finish = update.finish, await ticket.isSafe() else { return }
        await finish()
        log("Transaction finished: \(update.transactionId)")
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

        // Cache results
        for product in products {
            productsCache[product.productId] = product
        }

        return products
    }

    // MARK: - Purchase

    /// Orchestrates a purchase flow:
    /// 1. Guard against concurrent purchases
    /// 2. Invoke StoreKit purchase
    /// 3. Resolve success immediately: a transaction Apple verified is the proof of purchase
    /// 4. Emit `transaction {completed}` (`trial_started` for a free trial), then finish the transaction
    public func purchase(
        productId: String,
        distinctId: String?,
        placement: String? = nil,
        variantKey: String? = nil
    ) async -> PurchaseResult {
        guard !purchaseInFlight else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "A purchase is already in progress.")
            return PurchaseResult(success: false, error: error)
        }

        transactionEmitter?.emitCheckoutStarted(productId: productId)

        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) {
            return await performStoreKitPurchase(productId: productId, distinctId: distinctId, placement: placement, variantKey: variantKey)
        } else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.storeNotAvailable)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: placement)
            return PurchaseResult(success: false, error: error)
        }
        #else
        let error = PurchaseErrorFactory.create(PurchaseErrorCode.storeNotAvailable)
        transactionEmitter?.emitTransactionFailed(productId: productId, error: error.message, paywallId: placement)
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
        placement: String? = nil,
        variantKey: String? = nil
    ) async -> PurchaseResult {
        purchaseInFlight = true
        defer { purchaseInFlight = false }

        // Find StoreKit product
        let storeProducts: [StoreKit.Product]
        do {
            storeProducts = try await StoreKitManager.shared.getProducts(productIds: [productId])
        } catch {
            let purchaseError = PurchaseErrorFactory.create(PurchaseErrorCode.storeError, message: error.localizedDescription)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: error.localizedDescription, paywallId: placement)
            return PurchaseResult(success: false, error: purchaseError)
        }

        guard let storeProduct = storeProducts.first else {
            let error = PurchaseErrorFactory.create(PurchaseErrorCode.productNotFound)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: "product_not_found", paywallId: placement)
            return PurchaseResult(success: false, error: error)
        }

        // Who opens the sheet is who buys, even if the user changes while it is open.
        let buyer = transactionEmitter?.currentPerson()
        let erasuresBefore = UserDataErasure.count

        // Perform StoreKit purchase
        let transaction: StoreKit.Transaction
        let jwsRepresentation: String
        do {
            guard let outcome = try await StoreKitManager.shared.purchase(storeProduct, distinctId: distinctId) else {
                let error = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: "No transaction returned.")
                transactionEmitter?.emitTransactionFailed(productId: productId, error: "no_transaction_returned", paywallId: placement)
                return PurchaseResult(success: false, error: error)
            }
            transaction = outcome.transaction
            jwsRepresentation = outcome.jwsRepresentation
        } catch let purchaseError as PurchaseError {
            transactionEmitter?.emitTransactionFailed(productId: productId, error: purchaseError.message, paywallId: placement)
            return PurchaseResult(success: false, error: purchaseError)
        } catch {
            let err = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed, message: error.localizedDescription)
            transactionEmitter?.emitTransactionFailed(productId: productId, error: error.localizedDescription, paywallId: placement)
            return PurchaseResult(success: false, error: err)
        }

        let purchase = Purchase(
            productId: productId,
            transactionId: String(transaction.id),
            transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
            receipt: jwsRepresentation,
            platform: .ios
        )

        // Taken here, and not in the task: a `deleteUserData()` on the app's next line covers this sale.
        let erasures = UserDataErasure.count
        // The transaction knows what was charged, with the offer applied; the product, only its full price.
        var price = StoreKitManager.price(of: transaction)
        if price.amount == nil || price.currency == nil {
            price = StorePrice(amount: storeProduct.price, currency: storeProduct.priceFormatStyle.currencyCode, isFreeTrial: price.isFreeTrial)
        }
        Task { [price] in
            await UserDataErasure.asked.withValue(erasures) {
                await self.settle(
                    purchase: purchase,
                    price: price,
                    // Erased with the sheet open: the id of that person may not go out again.
                    buyer: erasures == erasuresBefore ? buyer : nil,
                    paywallId: placement,
                    variantId: variantKey,
                    finish: { await StoreKitManager.shared.finishTransaction(transaction) }
                )
            }
        }

        return PurchaseResult(success: true, purchase: purchase)
    }
    #endif

    /// Emit → finish, and only with the sale accepted or on disk: an app killed between the two still
    /// has it. Held in memory for the next `initialize()`, or without a `distinctId`, the transaction
    /// stays open, and StoreKit hands it over again on the next launch.
    ///
    /// Split out of `performStoreKitPurchase` (and parameterised on `finish`) so the
    /// ordering is testable without a real StoreKit transaction.
    func settle(
        purchase: Purchase,
        price: StorePrice,
        buyer: String?,
        paywallId: String?,
        variantId: String?,
        finish: () async -> Void
    ) async {
        // Without an emitter there is nothing to wait for.
        if let emitter = transactionEmitter {
            let ticket = SaleTicket(buyer: buyer ?? emitter.currentPerson())
            let emitted = await SaleTicket.current.withValue(ticket) {
                await emitter.trackPurchase(
                    productId: purchase.productId,
                    transactionId: purchase.transactionId,
                    price: price,
                    paywallId: paywallId,
                    variantId: variantId
                )
            }
            guard emitted, await ticket.isSafe() else {
                log("Transaction left open: \(purchase.transactionId)")
                return
            }
        }
        await finish()
        log("Transaction finished: \(purchase.transactionId)")
    }

    // MARK: - Restore

    /// Finishes and returns every active entitlement Apple verified. No request and no event: a restore
    /// is not a sale.
    public func restore(distinctId: String?) async -> [Purchase] {
        #if canImport(StoreKit)
        guard #available(iOS 15.0, macOS 12.0, *) else { return [] }

        return await restore(await StoreKitManager.shared.getActiveEntitlements().map { transaction, jwsRepresentation in
            let purchase = Purchase(
                productId: transaction.productID,
                transactionId: String(transaction.id),
                transactionDate: transaction.purchaseDate.timeIntervalSince1970 * 1000,
                receipt: jwsRepresentation,
                platform: .ios
            )
            return (purchase, { await StoreKitManager.shared.finishTransaction(transaction) })
        })
        #else
        return []
        #endif
    }

    /// Split out for the same reason as `settle`.
    func restore(_ owned: [(purchase: Purchase, finish: () async -> Void)]) async -> [Purchase] {
        for entitlement in owned { await entitlement.finish() }
        return owned.map(\.purchase)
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
