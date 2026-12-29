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
    /// When the store signed this copy: long after `purchaseDate` it is not a new purchase.
    var signedDate: Date { get }
    var isConsumable: Bool { get }
    var appAccountToken: UUID? { get }
    var price: Decimal? { get }
    var ownershipType: StoreKit.Transaction.OwnershipType { get }
    /// Renewed (`true`) or bought (`false`); `nil` when the store does not say.
    var isRenewalReason: Bool? { get }
    var appliedOfferType: StoreKit.Transaction.OfferType? { get }
    /// `rawValue` of the applied offer's `Transaction.Offer.PaymentMode` (iOS 17.2+).
    var offerPaymentMode: String? { get }
    var currencyIdentifier: String? { get }
    var revocationDate: Date? { get }
    var expirationDate: Date? { get }
    var isUpgraded: Bool { get }
    func finish() async
}

@available(iOS 15.0, macOS 12.0, *)
extension VerifiedTransaction {
    /// Surely a first purchase or a resubscription. For what arrives with nobody waiting.
    var isPurchase: Bool { originalID == id || isRenewalReason == false }
    /// Resubscription or renewal, the store does not say which (iOS 15 and 16).
    var isUnexplained: Bool { originalID != id && isRenewalReason == nil }
    /// Surely a renewal. For what the sheet returns, which in doubt is a sale.
    var isRenewal: Bool { originalID != id && isRenewalReason == true }

    /// A renewal that expired before the app opened again was paid all the same: it is only
    /// "canceled" when the store took it back or an upgrade replaced it.
    func updateType(now: Date = Date()) -> TransactionUpdateType {
        if revocationDate != nil { return .refunded }
        if isUpgraded { return .canceled }
        if isPurchase, let expirationDate, expirationDate < now { return .canceled }
        return .renewed
    }
}

@available(iOS 15.0, macOS 12.0, *)
extension StoreKit.Transaction: VerifiedTransaction {
    var isConsumable: Bool { productType == .consumable }

    var isRenewalReason: Bool? {
        if #available(iOS 17.0, macOS 14.0, *) {
            if reason == .renewal { return true }
            return reason == .purchase ? false : nil
        }
        // Before iOS 17 only the signed payload carries the reason.
        let payload = (try? JSONSerialization.jsonObject(with: jsonRepresentation)) as? [String: Any]
        switch payload?["transactionReason"] as? String {
        case "RENEWAL": return true
        case "PURCHASE": return false
        default: return nil
        }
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
