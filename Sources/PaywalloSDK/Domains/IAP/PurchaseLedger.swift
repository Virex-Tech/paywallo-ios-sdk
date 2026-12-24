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
    private static let intentMaxAgeMs: Double = 30 * 24 * 60 * 60 * 1000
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
    }

    private let storage: NativeStorage
    private let lock = NSLock()
    private var state: State
    private var claimed: Set<String> = []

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
            state.attempts[productId] = Intent(
                at: ms, distinctId: distinctId, paywallId: paywallId, variantId: variantId
            )
        }
    }

    /// The attempt went to approval. The first request is the one kept.
    func markPending(_ productId: String) {
        mutate { state in
            guard let attempt = state.attempts.removeValue(forKey: productId) else { return }
            if state.pending[productId] == nil { state.pending[productId] = attempt }
        }
    }

    /// Cancelled or failed: forgets the attempt, never a pending purchase.
    func clearAttempt(_ productId: String) {
        mutate { $0.attempts[productId] = nil }
    }

    func clearIntent(_ productId: String) {
        mutate { state in
            state.attempts[productId] = nil
            state.pending[productId] = nil
        }
    }

    /// The open purchase this transaction answers (not an older renewal).
    func intent(productId: String, purchaseDate: Date) -> Intent? {
        let purchasedMs = purchaseDate.timeIntervalSince1970 * 1000
        return locked {
            [state.pending[productId], state.attempts[productId]]
                .compactMap { $0 }
                .first { purchasedMs >= $0.at - Self.clockSlackMs }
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
