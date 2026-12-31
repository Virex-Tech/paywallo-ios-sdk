import Foundation

/// Persisted bookkeeping that keeps a sale from being lost or emitted twice across launches:
/// which transactions already produced their event, and the purchases still open. A pending
/// purchase (Ask to Buy) is kept apart from the attempt in progress, so that a second tap
/// that gets cancelled does not forget it.
final class PurchaseLedger: @unchecked Sendable {
    /// One instance for the whole app: two would overwrite each other's state.
    static let shared = PurchaseLedger()
    static let storageKey = "@paywallo:iap_ledger"
    private static let maxIds = 500
    private static let maxBuyers = 10
    /// Longest a stored intent lives: a pending purchase may take this long to be approved.
    private static let intentMaxAgeMs: Double = 30 * 24 * 60 * 60 * 1000
    /// How long after the tap the charge of a purchase may be dated, when the sheet never
    /// answered and when the store answered "cancelled" or an error.
    private static let attemptWindowMs: Double = 24 * 60 * 60 * 1000
    private static let failedWindowMs: Double = 60 * 60 * 1000
    /// Device clock and App Store clock are not the same clock.
    private static let clockSlackMs: Double = 5 * 60 * 1000

    struct Intent: Codable, Equatable {
        var at: Double
        var distinctId: String?
        var paywallId: String?
        var variantId: String?
    }

    /// An open purchase of a user erased by `deleteUserData()`, without the name.
    private struct Erased: Codable {
        let productId: String
        let from: Double
        let until: Double
        /// Hash of the account token it was bought under, when there was one.
        let token: String?
    }

    /// A consumable paid and not handed over yet: the store does not give it back once finished.
    /// Without the buyer: an id left behind by `reset()` never taps again, so whoever does gets it.
    struct Owed: Codable {
        let transactionId: String
        let productId: String
        let purchasedAt: Double
    }

    private struct State: Codable {
        var emitted: [String] = []
        var attempts: [String: Intent] = [:]
        var pending: [String: Intent] = [:]
        /// Transactions of purchases the SDK started: it finishes only these and `subscriptions`.
        var owned: [String]?
        /// Original ids of the subscriptions the SDK sold: it finishes their renewals too.
        var subscriptions: [String]?
        /// Cancelled or failed attempts: the store may still charge them.
        var failed: [String: Intent]?
        /// Who opened the store sheet on this device. The App Store delivers a purchase to
        /// every device of the Apple ID, whoever is using it.
        var buyers: [String]?
        var erased: [Erased]?
        var owed: [Owed]?
        /// Consumables already handed over: one still open in the store may come back.
        var delivered: [String]?
    }

    /// What was known when the sheet opened, to tell a new sale from an earlier one.
    struct BeforeSheet {
        let recorded: Set<String>
        let delivered: Set<String>
        /// An attempt the store never answered, about to be replaced by the new one.
        let attempt: Intent?
    }

    private let storage: NativeStorage
    private let lock = NSLock()
    private var state: State
    private var claimed: Set<String> = []
    /// Erased in this process: a sheet opened before may still answer for them.
    private var forgotten: Set<String> = []
    /// Open purchase ("slot:productId") → the only transaction that may answer it.
    private var reserved: [String: String] = [:]

    init(storage: NativeStorage = .shared) {
        self.storage = storage
        let data = storage.get(Self.storageKey)?.data(using: .utf8)
        state = data.flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// `true` for the first caller only; `release` gives the id back when nothing was sent.
    func claim(_ transactionId: String) -> Bool {
        locked {
            guard !state.emitted.contains(transactionId) else { return false }
            return claimed.insert(transactionId).inserted
        }
    }

    func release(_ transactionId: String) {
        locked { _ = claimed.remove(transactionId) }
    }

    func markEmitted(_ transactionId: String) {
        mutate { state in
            guard !state.emitted.contains(transactionId) else { return }
            state.emitted = Array((state.emitted + [transactionId]).suffix(Self.maxIds))
        }
    }

    func wasEmitted(_ transactionId: String) -> Bool {
        locked { state.emitted.contains(transactionId) }
    }

    func markOwned(_ transactionId: String) {
        mutate { state in
            let owned = state.owned ?? []
            guard !owned.contains(transactionId) else { return }
            state.owned = Array((owned + [transactionId]).suffix(Self.maxIds))
        }
    }

    func isOwned(_ transactionId: String) -> Bool {
        locked { state.owned?.contains(transactionId) ?? false }
    }

    /// Not `owned`: that one also has what another SDK sold and the sheet handed back.
    func markSold(subscription originalId: String) {
        mutate { state in
            let sold = state.subscriptions ?? []
            guard !sold.contains(originalId) else { return }
            state.subscriptions = Array((sold + [originalId]).suffix(Self.maxIds))
        }
    }

    func hasSold(subscription originalId: String) -> Bool {
        locked { state.subscriptions?.contains(originalId) ?? false }
    }

    func beforeSheet(_ productId: String) -> BeforeSheet {
        locked {
            BeforeSheet(
                recorded: claimed.union(state.emitted),
                delivered: Set(state.delivered ?? []),
                attempt: state.attempts[productId]
            )
        }
    }

    /// The user of this device whose token went with a purchase.
    func buyer(of token: UUID) -> String? {
        locked { state.buyers?.last { Self.accountToken(for: $0) == token } }
    }

    /// `deleteUserData()`: a late approval must not recreate the erased user on the server.
    func forgetBuyer(_ distinctId: String) {
        mutate { state in
            forgotten.insert(distinctId)
            let token = Self.hash(Self.accountToken(for: distinctId))
            let open: [([String: Intent], Double)] = [
                (state.pending, Self.intentMaxAgeMs),
                // Its sheet may still answer "pending".
                (state.attempts, Self.intentMaxAgeMs),
                (state.failed ?? [:], Self.failedWindowMs),
            ]
            for (intents, window) in open {
                for (productId, intent) in intents where intent.distinctId == distinctId {
                    let erased = Erased(
                        productId: productId, from: intent.at, until: intent.at + window, token: token
                    )
                    state.erased = (state.erased ?? []) + [erased]
                }
            }
            state.buyers = state.buyers?.filter { $0 != distinctId }
            state.attempts = state.attempts.filter { $0.value.distinctId != distinctId }
            state.pending = state.pending.filter { $0.value.distinctId != distinctId }
            state.failed = state.failed?.filter { $0.value.distinctId != distinctId }
        }
    }

    /// Erased since this process started.
    func wasForgotten(_ distinctId: String?) -> Bool {
        guard let distinctId else { return false }
        return locked { forgotten.contains(distinctId) }
    }

    /// Started here by a user erased since.
    func isErased(productId: String, purchaseDate: Date, token: UUID?) -> Bool {
        let purchasedMs = purchaseDate.timeIntervalSince1970 * 1000
        let hash = Self.hash(token)
        return locked {
            (state.erased ?? []).contains {
                $0.productId == productId && $0.token == hash
                    && purchasedMs >= $0.from - Self.clockSlackMs && purchasedMs <= $0.until
            }
        }
    }

    private static func hash(_ token: UUID?) -> String? {
        token.map { deterministicUUID("erased:\($0.uuidString)") }
    }

    // MARK: - Consumables to hand over

    /// Written before the store forgets the purchase, and kept until `markDelivered`, however long.
    func owe(_ transactionId: String, productId: String, purchaseDate: Date) {
        mutate { state in
            let owed = state.owed ?? []
            guard state.delivered?.contains(transactionId) != true,
                  !owed.contains(where: { $0.transactionId == transactionId }) else { return }
            let entry = Owed(
                transactionId: transactionId, productId: productId,
                purchasedAt: purchaseDate.timeIntervalSince1970 * 1000
            )
            state.owed = owed + [entry]
        }
    }

    func owed(_ productId: String) -> Owed? {
        locked { state.owed?.first { $0.productId == productId } }
    }

    func isOwed(_ transactionId: String) -> Bool {
        locked { state.owed?.contains { $0.transactionId == transactionId } ?? false }
    }

    func markDelivered(_ transactionId: String) {
        mutate { state in
            guard state.owed?.contains(where: { $0.transactionId == transactionId }) == true else { return }
            state.owed?.removeAll { $0.transactionId == transactionId }
            state.delivered = Array(((state.delivered ?? []) + [transactionId]).suffix(Self.maxIds))
        }
    }

    /// Refunded before it was handed over.
    func dropOwed(_ transactionId: String) {
        mutate { state in state.owed?.removeAll { $0.transactionId == transactionId } }
    }

    /// The purchase about to open the store sheet. `nil` when it did not reach the disk: without
    /// it a sale could be lost, so the sheet must not open.
    @discardableResult
    func recordIntent(
        _ productId: String,
        distinctId: String? = nil,
        paywallId: String? = nil,
        variantId: String? = nil,
        at now: Date = Date()
    ) -> Intent? {
        let ms = now.timeIntervalSince1970 * 1000
        let intent = Intent(at: ms, distinctId: distinctId, paywallId: paywallId, variantId: variantId)
        let saved = mutate(undoIfNotSaved: true) { state in
            state.attempts = state.attempts.filter { ms - $0.value.at < Self.intentMaxAgeMs }
            state.pending = state.pending.filter { ms - $0.value.at < Self.intentMaxAgeMs }
            state.failed = state.failed?.filter { ms - $0.value.at < Self.failedWindowMs }
            state.erased = state.erased?.filter { ms - $0.from < Self.intentMaxAgeMs }
            // The store never answered this one and may still charge it, for that buyer.
            if let unanswered = state.attempts[productId] {
                state.failed = (state.failed ?? [:]).merging([productId: unanswered]) { _, new in new }
                reserved["failed:\(productId)"] = reserved["attempt:\(productId)"]
            }
            reserved["attempt:\(productId)"] = nil
            state.attempts[productId] = intent
            if let distinctId, Self.accountToken(for: distinctId) != nil {
                let others = (state.buyers ?? []).filter { $0 != distinctId }
                state.buyers = Array((others + [distinctId]).suffix(Self.maxBuyers))
            }
        }
        return saved ? intent : nil
    }

    /// Removes the attempt whose sheet answered (`nil`: the current one). A late answer finds it
    /// under `failed` when a newer tap took its place, and the newer one stays.
    private static func take(_ productId: String, _ answered: Intent?, from state: inout State) -> Intent? {
        if answered == nil || state.attempts[productId] == answered {
            return state.attempts.removeValue(forKey: productId)
        }
        guard state.failed?[productId] == answered else { return nil }
        return state.failed?.removeValue(forKey: productId)
    }

    /// The attempt went to approval. The first request is the one kept.
    func markPending(_ productId: String, _ answered: Intent? = nil) {
        mutate { state in
            guard let attempt = Self.take(productId, answered, from: &state) else { return }
            if state.pending[productId] == nil { state.pending[productId] = attempt }
        }
    }

    /// Cancelled or failed: kept for a while, apart from a pending purchase. The store may
    /// say so and still charge (payment fixed in Settings, authentication in the bank app).
    func markFailed(_ productId: String, _ answered: Intent? = nil) {
        mutate { state in
            guard let attempt = Self.take(productId, answered, from: &state) else { return }
            state.failed = (state.failed ?? [:]).merging([productId: attempt]) { _, new in new }
            reserved["failed:\(productId)"] = nil
        }
    }

    /// The sheet answered with something that is not a new sale.
    func closeAttempt(_ productId: String, _ answered: Intent? = nil) {
        mutate { state in
            _ = Self.take(productId, answered, from: &state)
            if state.attempts[productId] == nil { reserved["attempt:\(productId)"] = nil }
        }
    }

    func clearIntent(_ productId: String) {
        mutate { state in
            state.attempts[productId] = nil
            state.pending[productId] = nil
            state.failed?[productId] = nil
            for slot in ["pending", "attempt", "failed"] { reserved["\(slot):\(productId)"] = nil }
        }
    }

    /// The token `purchase()` sends to the store for this buyer.
    static func accountToken(for distinctId: String?) -> UUID? {
        let prefix = "$paywallo_anon:"
        var raw = distinctId ?? ""
        if raw.hasPrefix(prefix) { raw = String(raw.dropFirst(prefix.count)) }
        guard let uuid = UUID(uuidString: raw) else { return nil }
        let bytes = uuid.uuid
        return (bytes.6 & 0xF0) >> 4 == 4 && (bytes.8 & 0xC0) >> 6 == 2 ? uuid : nil
    }

    /// Not older than the tap, not too long after it, and not bought under another token.
    private static func canAnswer(_ intent: Intent, within window: Double, _ purchaseDate: Date, _ token: UUID?) -> Bool {
        let purchasedMs = purchaseDate.timeIntervalSince1970 * 1000
        return purchasedMs >= intent.at - clockSlackMs
            && purchasedMs <= intent.at + window
            && (token == nil || token == accountToken(for: intent.distinctId))
    }

    /// Open purchases this transaction can answer. Call under `lock`.
    private func candidates(
        _ productId: String, _ purchaseDate: Date, _ token: UUID?, longest: Double = .infinity
    ) -> [(slot: String, intent: Intent)] {
        let open: [(String, Intent?, Double)] = [
            ("pending", state.pending[productId], Self.intentMaxAgeMs),
            ("attempt", state.attempts[productId], Self.attemptWindowMs),
            ("failed", state.failed?[productId], Self.failedWindowMs),
        ]
        return open.compactMap { slot, intent, window in
            guard let intent, Self.canAnswer(intent, within: min(window, longest), purchaseDate, token) else { return nil }
            // After a cancel or an error the same product may be bought through another SDK:
            // only the token we sent, when we sent one, tells the late charge is ours.
            guard slot != "failed" || token == Self.accountToken(for: intent.distinctId) else { return nil }
            return ("\(slot):\(productId)", intent)
        }
    }

    /// The open purchase this transaction answers, without taking it.
    func intent(productId: String, purchaseDate: Date, accountToken: UUID? = nil) -> Intent? {
        locked { candidates(productId, purchaseDate, accountToken).first?.intent }
    }

    /// The purchase started before this sheet that an earlier transaction answers.
    func earlierIntent(
        productId: String, purchaseDate: Date, accountToken: UUID?, before: BeforeSheet
    ) -> Intent? {
        if let attempt = before.attempt,
           Self.canAnswer(attempt, within: Self.attemptWindowMs, purchaseDate, accountToken) { return attempt }
        return intent(productId: productId, purchaseDate: purchaseDate, accountToken: accountToken)
    }

    /// Takes the open purchase for one transaction: no other may answer it until it is
    /// cleared or released. Synchronous, so two deliveries cannot both take it.
    /// `mayBeRenewal`: only a charge near the tap, before any renewal of it could happen.
    func reserveIntent(
        productId: String, purchaseDate: Date, accountToken: UUID?, transactionId: String, mayBeRenewal: Bool = false
    ) -> Intent? {
        locked {
            let longest = mayBeRenewal ? Self.attemptWindowMs : .infinity
            let found = candidates(productId, purchaseDate, accountToken, longest: longest)
                .first { reserved[$0.slot] == nil || reserved[$0.slot] == transactionId }
            if let found { reserved[found.slot] = transactionId }
            return found?.intent
        }
    }

    /// Gives the purchase back when nothing was recorded.
    func releaseIntent(_ transactionId: String) {
        locked {
            // Another delivery of the same transaction is recording it right now.
            guard !claimed.contains(transactionId) else { return }
            reserved = reserved.filter { $0.value != transactionId }
        }
    }

    func matchesIntent(productId: String, purchaseDate: Date) -> Bool {
        intent(productId: productId, purchaseDate: purchaseDate) != nil
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// `false` when the change is only in memory; with `undoIfNotSaved`, not even there.
    @discardableResult
    private func mutate(undoIfNotSaved: Bool = false, _ body: (inout State) -> Void) -> Bool {
        locked { () -> Bool in
            let before = (state, reserved)
            body(&state)
            if let data = try? JSONEncoder().encode(state), let json = String(data: data, encoding: .utf8) {
                storage.set(Self.storageKey, value: json)
                // UserDefaults never reports a failed write.
                if storage.get(Self.storageKey) == json { return true }
            }
            if undoIfNotSaved { (state, reserved) = before }
            return false
        }
    }
}
