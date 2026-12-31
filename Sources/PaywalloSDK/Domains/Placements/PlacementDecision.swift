import Foundation

/// A verified, active StoreKit transaction.
struct StorePurchase: Equatable {
    let productId: String
    let isAutoRenewable: Bool
}

struct SubscriptionSnapshot: Equatable {
    enum Status: String {
        case active, inactive, unknown
    }

    var status: Status = .unknown
    var entitlements: Set<String> = []
    /// `device.subscriptionState`; no part in who is a subscriber.
    var state: String?

    /// Active entitlements = products of the local transactions ∪ the server's product,
    /// mapped by `products[].entitlements` (CONTRATO §4). `localProductIds` is `nil` when the
    /// store did not answer: that does not prove there is no purchase.
    static func resolve(
        localProductIds: [String]?,
        remote: SubscriptionStatusResponse?,
        products: [String: ConfigProduct],
        confirmedAt: Date? = nil,
        now: Date = Date()
    ) -> SubscriptionSnapshot {
        let lapsed = remote?.isLapsed(confirmedAt: confirmedAt, now: now) ?? false
        let remoteActive = (remote?.hasActiveSubscription ?? false) && !lapsed

        var ids = Set(localProductIds ?? [])
        if remoteActive, let id = remote?.subscription?.productId { ids.insert(id) }

        var snapshot = SubscriptionSnapshot()
        var subscriber = remoteActive
        for id in ids {
            let product = product(id, in: products)
            snapshot.entitlements.formUnion(product?.entitlements ?? [])
            // An unmapped product counts as a subscriber.
            if product.map(countsAsSubscriber) ?? true { subscriber = true }
        }
        snapshot.status = subscriber ? .active : (remote != nil && localProductIds != nil ? .inactive : .unknown)
        return snapshot
    }

    /// For access, not for audiences: an unmapped product counts only when the store calls it
    /// a subscription, so a one-time "remove ads" sold elsewhere is not one.
    static func grantsAccess(_ purchase: StorePurchase, products: [String: ConfigProduct]) -> Bool {
        product(purchase.productId, in: products).map(countsAsSubscriber) ?? purchase.isAutoRenewable
    }

    private static func product(_ id: String, in products: [String: ConfigProduct]) -> ConfigProduct? {
        products.values.first { $0.appleProductId == id }
            // The other store's id only matters for a purchase reported by the server.
            ?? products.values.first { $0.googleProductId == id }
    }

    /// A plain consumable does not make a subscriber.
    private static func countsAsSubscriber(_ product: ConfigProduct) -> Bool {
        product.type != "consumable" || !(product.entitlements ?? []).isEmpty
    }
}

/// The server's answer and when it gave it.
struct ConfirmedSubscription {
    let status: SubscriptionStatusResponse
    let confirmedAt: Date

    /// `device.subscriptionState`: absent when unknown to this version or no longer certain.
    func state(isSubscriber: Bool, now: Date) -> String? {
        guard let state = status.subscriptionState else { return nil }
        switch state {
        case "active", "trial", "cancelled", "trial_cancelled":
            return status.isLapsed(confirmedAt: confirmedAt, now: now) ? nil : state
        case "none", "expired":
            // In sandbox, or without the store notices, the server does not know the subscription.
            return isSubscriber ? nil : state
        case "billing_issue":
            return state
        default:
            return nil
        }
    }
}

extension SubscriptionStatusResponse {
    /// An "active" given after `expires_at` means the server knows about the expiry and kept
    /// it (renewal on its way, grace period): it holds for 1 hour. One given before stops
    /// counting at the expiry.
    func isLapsed(confirmedAt: Date?, now: Date) -> Bool {
        guard let expiry = subscription?.expiresAt.flatMap({ Comparison.isoTime(.string($0)) }),
              expiry < now.timeIntervalSince1970 * 1000 else { return false }
        guard let confirmedAt, confirmedAt.timeIntervalSince1970 * 1000 >= expiry else { return true }
        return now.timeIntervalSince(confirmedAt) >= 60 * 60
    }
}

struct PlacementMatch {
    let campaign: ConfigCampaign
    let audience: ConfigAudience
    let variant: ConfigVariant
}

/// Everything a decision reads, frozen for the whole call.
struct PlacementSnapshot {
    /// Store generation at capture: a `reset()` afterwards forbids writing.
    var generation = 0
    let config: PlacementConfigDocument
    let distinctId: String
    let subscription: SubscriptionSnapshot
    let context: EvaluationContext
    /// Of a tester: the display limits do not apply.
    var isTest = false
}

@MainActor
enum PlacementDecision {
    static func matchesEntitlement(_ filter: EntitlementFilter?, _ subscription: SubscriptionSnapshot) -> Bool {
        guard let filter else { return true }
        switch filter.mode {
        case "all": return true
        case "unsubscribed": return subscription.status != .active
        case "specific":
            return (filter.rules ?? []).allSatisfy {
                subscription.entitlements.contains($0.identifier) == ($0.state == "active")
            }
        default: return false
        }
    }

    private static func variant(
        _ audience: ConfigAudience, _ snapshot: PlacementSnapshot, _ store: PlacementStore
    ) -> ConfigVariant? {
        let stored = store.state.assignments[audience.id]
        let assigned = Murmur3.assignVariant(
            audience.variants ?? [],
            epoch: audience.epoch,
            stored: stored.map { ($0.epoch, $0.variantId) },
            bucket: Murmur3.bucket(distinctId: snapshot.distinctId, key: "\(audience.id):\(audience.epoch)")
        )
        return assigned?.isKnown == true ? assigned : nil
    }

    private static func allows(
        _ audience: ConfigAudience, _ snapshot: PlacementSnapshot, _ store: PlacementStore
    ) -> Bool {
        snapshot.isTest || store.allows(audience.id, audience.limit, now: snapshot.context.now)
    }

    /// Audiences in order: entitlement → filter → limit. The first that passes wins.
    static func match(
        _ campaigns: [ConfigCampaign], _ snapshot: PlacementSnapshot, _ store: PlacementStore
    ) -> PlacementMatch? {
        for campaign in campaigns {
            for audience in campaign.audiences ?? [] {
                guard matchesEntitlement(audience.entitlement, snapshot.subscription),
                      ConditionEvaluator.evaluate(audience.filter, snapshot.context),
                      allows(audience, snapshot, store) else { continue }
                return variant(audience, snapshot, store).map {
                    PlacementMatch(campaign: campaign, audience: audience, variant: $0)
                }
            }
        }
        return nil
    }

    /// Preload: the paywall of the first "yes" and of the "maybes" before it; never holdout.
    static func preloadCandidates(
        _ campaign: ConfigCampaign, _ snapshot: PlacementSnapshot, _ store: PlacementStore
    ) -> [PlacementMatch] {
        var found: [PlacementMatch] = []
        for audience in campaign.audiences ?? [] {
            guard matchesEntitlement(audience.entitlement, snapshot.subscription) else { continue }
            let result = ConditionEvaluator.evaluateForPreload(audience.filter, snapshot.context)
            guard result != .no, allows(audience, snapshot, store) else { continue }
            if let variant = variant(audience, snapshot, store), !variant.isHoldout {
                found.append(PlacementMatch(campaign: campaign, audience: audience, variant: variant))
            }
            if result == .yes { break }
        }
        return found
    }
}
