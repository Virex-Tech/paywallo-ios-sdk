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

    private struct State: Codable {
        var emitted: [String] = []
        var attempts: [String: Intent] = [:]
        var pending: [String: Intent] = [:]
        /// Transactions of purchases the SDK started: the only ones it finishes.
        var owned: [String]?
        /// Cancelled or failed attempts: the store may still charge them.
        var failed: [String: Intent]?
        /// Who opened the store sheet on this device. The App Store delivers a purchase to
        /// every device of the Apple ID, whoever is using it.
        var buyers: [String]?
    }

    /// What was known when the sheet opened, to tell a new sale from an earlier one.
    struct BeforeSheet {
        let recorded: Set<String>
        /// An attempt the store never answered, about to be replaced by the new one.
        let attempt: Intent?
    }

    private let storage: NativeStorage
    private let lock = NSLock()
    private var state: State
    private var claimed: Set<String> = []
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

    func beforeSheet(_ productId: String) -> BeforeSheet {
        locked {
            BeforeSheet(recorded: claimed.union(state.emitted), attempt: state.attempts[productId])
        }
    }

    /// The user of this device whose token went with a purchase.
    func buyer(of token: UUID) -> String? {
        locked { state.buyers?.last { Self.accountToken(for: $0) == token } }
    }

    /// `deleteUserData()`: a late approval must not recreate the erased user on the server.
    func forgetBuyer(_ distinctId: String) {
        mutate { state in
            state.buyers = state.buyers?.filter { $0 != distinctId }
            state.attempts = state.attempts.filter { $0.value.distinctId != distinctId }
            state.pending = state.pending.filter { $0.value.distinctId != distinctId }
            state.failed = state.failed?.filter { $0.value.distinctId != distinctId }
        }
    }

    /// The purchase about to open the store sheet.
    func recordIntent(
        _ productId: String,
        distinctId: String? = nil,
        paywallId: String? = nil,
        variantId: String? = nil,
        at now: Date = Date()
    ) {
        let ms = now.timeIntervalSince1970 * 1000
        mutate { state in
            state.attempts = state.attempts.filter { ms - $0.value.at < Self.intentMaxAgeMs }
            state.pending = state.pending.filter { ms - $0.value.at < Self.intentMaxAgeMs }
            state.failed = state.failed?.filter { ms - $0.value.at < Self.failedWindowMs }
            reserved["attempt:\(productId)"] = nil
            state.attempts[productId] = Intent(
                at: ms, distinctId: distinctId, paywallId: paywallId, variantId: variantId
            )
            if let distinctId, Self.accountToken(for: distinctId) != nil {
                let others = (state.buyers ?? []).filter { $0 != distinctId }
                state.buyers = Array((others + [distinctId]).suffix(Self.maxBuyers))
            }
        }
    }

    /// The attempt went to approval. The first request is the one kept.
    func markPending(_ productId: String) {
        mutate { state in
            guard let attempt = state.attempts.removeValue(forKey: productId) else { return }
            if state.pending[productId] == nil { state.pending[productId] = attempt }
        }
    }

    /// Cancelled or failed: kept for a while, apart from a pending purchase. The store may
    /// say so and still charge (payment fixed in Settings, authentication in the bank app).
    func markFailed(_ productId: String) {
        mutate { state in
            guard let attempt = state.attempts.removeValue(forKey: productId) else { return }
            state.failed = (state.failed ?? [:]).merging([productId: attempt]) { _, new in new }
            reserved["failed:\(productId)"] = nil
        }
    }

    /// The sheet answered with something that is not a new sale.
    func closeAttempt(_ productId: String) {
        mutate { state in
            state.attempts[productId] = nil
            reserved["attempt:\(productId)"] = nil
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
        _ productId: String, _ purchaseDate: Date, _ token: UUID?
    ) -> [(slot: String, intent: Intent)] {
        let open: [(String, Intent?, Double)] = [
            ("pending", state.pending[productId], Self.intentMaxAgeMs),
            ("attempt", state.attempts[productId], Self.attemptWindowMs),
            ("failed", state.failed?[productId], Self.failedWindowMs),
        ]
        return open.compactMap { slot, intent, window in
            guard let intent, Self.canAnswer(intent, within: window, purchaseDate, token) else { return nil }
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
    func reserveIntent(
        productId: String, purchaseDate: Date, accountToken: UUID?, transactionId: String
    ) -> Intent? {
        locked {
            let found = candidates(productId, purchaseDate, accountToken)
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

    private func mutate(_ body: (inout State) -> Void) {
        locked {
            body(&state)
            guard let data = try? JSONEncoder().encode(state),
                  let json = String(data: data, encoding: .utf8) else { return }
            storage.set(Self.storageKey, value: json)
        }
    }
}
