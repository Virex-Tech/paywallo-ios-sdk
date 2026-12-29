import Foundation

#if canImport(StoreKit)
import StoreKit
#endif

/// What a verified StoreKit transaction says about a sale, independent of where it came from.
struct SaleFacts: Equatable {
    let productId: String
    let transactionId: String
    /// Amount actually charged (introductory price included).
    var price: Double?
    var currency: String?
    var isFreeTrial = false
    /// Regular price of the product, reported alongside a free trial.
    var fullPrice: Double?
    /// Milliseconds since Unix epoch; `nil` means "now".
    var timestamp: TimeInterval?
    /// `price` and `currency` were both reported by the store transaction, not the catalog.
    var priceFromStore = false
    /// Introductory offer whose price neither the transaction nor the catalog told: the sale
    /// waits, because the regular price would be wrong.
    var isPriceMissing = false
    /// Overrides the event type (`renewed`, `refunded`, `canceled`).
    var kind: String?
    /// Who bought, and from which paywall, when known from the purchase that started it.
    var distinctId: String?
    var paywallId: String?
    var variantId: String?
    /// Bought under the account token of nobody known on this device, or of another SDK.
    var isOtherAccount = false
    /// The period it paid for is over: it counts as money, not as access.
    var isLapsed = false

    /// What was charged. The catalog only fills what the transaction does not carry.
    static func charge(
        transactionPrice: Double?,
        transactionCurrency: String?,
        isFreeTrial: Bool,
        isIntroductory: Bool,
        introductoryPrice: Double?,
        regularPrice: Double?,
        catalogCurrency: String?
    ) -> (price: Double?, currency: String?, fromStore: Bool) {
        let price = isFreeTrial
            ? transactionPrice ?? 0
            : transactionPrice ?? (isIntroductory ? introductoryPrice : nil) ?? regularPrice
        // A free trial is charged zero by the applied offer itself.
        let fromStore = transactionCurrency != nil && (transactionPrice != nil || isFreeTrial)
        return (price, transactionCurrency ?? catalogCurrency, fromStore)
    }

    #if canImport(StoreKit)
    @available(iOS 15.0, macOS 12.0, *)
    init(transaction: some VerifiedTransaction, storeProduct: StoreKit.Product?, cached: Product?) {
        productId = transaction.productID
        transactionId = String(transaction.id)

        let intro = storeProduct?.subscription?.introductoryOffer
        let introPrice = intro.map { NSDecimalNumber(decimal: $0.price).doubleValue }
        let regular = storeProduct.map { NSDecimalNumber(decimal: $0.price).doubleValue } ?? cached?.priceValue
        let paid = transaction.price.map { NSDecimalNumber(decimal: $0).doubleValue }
        var isIntroductory = false

        if #available(iOS 17.2, macOS 14.2, *) {
            isFreeTrial = transaction.offerPaymentMode == StoreKit.Transaction.Offer.PaymentMode.freeTrial.rawValue
            isIntroductory = transaction.appliedOfferType == .introductory
        } else if transaction.appliedOfferType == .introductory {
            isFreeTrial = intro?.paymentMode == .freeTrial || paid == 0
            isIntroductory = true
        }

        isPriceMissing = isIntroductory && !isFreeTrial && paid == nil && storeProduct == nil

        let transactionCurrency = transaction.currencyIdentifier
        let charged = Self.charge(
            transactionPrice: paid,
            transactionCurrency: transactionCurrency,
            isFreeTrial: isFreeTrial,
            isIntroductory: isIntroductory,
            introductoryPrice: introPrice,
            regularPrice: isPriceMissing ? nil : regular,
            catalogCurrency: storeProduct?.priceFormatStyle.currencyCode ?? cached?.currency
        )
        price = charged.price
        currency = charged.currency
        priceFromStore = charged.fromStore
        fullPrice = regular
        timestamp = transaction.purchaseDate.timeIntervalSince1970 * 1000
        isLapsed = transaction.expirationDate.map { $0 < Date() } ?? false
    }
    #endif

    init(
        productId: String,
        transactionId: String,
        price: Double? = nil,
        currency: String? = nil,
        isFreeTrial: Bool = false,
        fullPrice: Double? = nil,
        timestamp: TimeInterval? = nil
    ) {
        self.productId = productId
        self.transactionId = transactionId
        self.price = price
        self.currency = currency
        self.isFreeTrial = isFreeTrial
        self.fullPrice = fullPrice
        self.timestamp = timestamp
    }
}
