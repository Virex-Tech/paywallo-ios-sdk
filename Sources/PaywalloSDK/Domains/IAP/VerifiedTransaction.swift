import Foundation

#if canImport(StoreKit)
import StoreKit

/// What the SDK reads from a verified store transaction. StoreKit's type cannot be built
/// outside the store, so the rules applied to it are written against this.
@available(iOS 15.0, macOS 12.0, *)
protocol VerifiedTransaction: Sendable {
    var id: UInt64 { get }
    var originalID: UInt64 { get }
    var productID: String { get }
    var purchaseDate: Date { get }
    var appAccountToken: UUID? { get }
    var price: Decimal? { get }
    var ownershipType: StoreKit.Transaction.OwnershipType { get }
    /// The store says this was bought, not renewed.
    var isPurchaseReason: Bool { get }
    var appliedOfferType: StoreKit.Transaction.OfferType? { get }
    /// `rawValue` of the applied offer's `Transaction.Offer.PaymentMode` (iOS 17.2+).
    var offerPaymentMode: String? { get }
    var currencyIdentifier: String? { get }
    func finish() async
}

@available(iOS 15.0, macOS 12.0, *)
extension StoreKit.Transaction: VerifiedTransaction {
    var isPurchaseReason: Bool {
        if #available(iOS 17.0, macOS 14.0, *) { return reason == .purchase }
        // Before iOS 17 only the signed payload carries the reason.
        let payload = (try? JSONSerialization.jsonObject(with: jsonRepresentation)) as? [String: Any]
        return payload?["transactionReason"] as? String == "PURCHASE"
    }

    var appliedOfferType: StoreKit.Transaction.OfferType? {
        if #available(iOS 17.2, macOS 14.2, *) { return offer?.type }
        return offerType
    }

    var offerPaymentMode: String? {
        if #available(iOS 17.2, macOS 14.2, *) { return offer?.paymentMode?.rawValue }
        return nil
    }

    var currencyIdentifier: String? {
        if #available(iOS 16.0, macOS 13.0, *) { return currency?.identifier }
        return currencyCode
    }
}
#endif
