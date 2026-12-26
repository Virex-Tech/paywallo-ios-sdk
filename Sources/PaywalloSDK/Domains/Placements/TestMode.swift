import Foundation

/// The dashboard's test mode. Only the server turns it on, for the user it says is a tester and
/// until the time it gives; what is bought meanwhile exists on this device alone.
final class TestMode: @unchecked Sendable {
    struct Purchase: Equatable {
        let productId: String
        let isTrial: Bool
    }

    private struct State: Codable {
        let userId: String
        /// By the device's clock.
        let until: Date
        /// Time of the server's last answer.
        let answeredAt: Date
        /// Latest time this device showed since then.
        var seenAt: Date
        /// In memory only: opening the app again gives the tester the paywall back.
        var purchases: [Purchase] = []

        enum CodingKeys: String, CodingKey { case userId, until, answeredAt, seenAt }
    }

    /// How often `seenAt` goes to disk.
    private static let saveStep: TimeInterval = 60 * 60
    /// A clock corrected by less than this was not set back.
    private static let clockSlack: TimeInterval = 5 * 60
    /// Longest the last answer holds under a clock that was set back.
    private static let maxSilence: TimeInterval = 24 * 60 * 60

    private let storage: NativeStorage
    private let now: () -> Date
    /// Everything below is reached from any thread: under `lock`.
    private let lock = NSLock()
    private var userId: String?
    private var state: State?
    private var savedAt = Date.distantPast
    /// Tail of the writes, so they land in order.
    private var writing: Task<Void, Never>?

    init(storage: NativeStorage = .shared, now: @escaping () -> Date = { Date() }) {
        self.storage = storage
        self.now = now
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Keychain only: `UserDefaults` is a file anyone can edit in a backup.
    func load() async {
        await saved()
        guard let raw = await storage.secureGet(PaywalloConstants.testModeKey),
              let stored = try? JSONDecoder().decode(State.self, from: Data(raw.utf8)) else { return }
        locked {
            guard state == nil else { return }
            state = stored
            savedAt = stored.seenAt
        }
    }

    /// Everything decided so far is on disk.
    func saved() async {
        let task = locked { writing }
        await task?.value
    }

    func setUser(_ userId: String?) {
        locked {
            self.userId = userId
            if let state, state.userId != userId { drop() }
        }
    }

    /// What the server said about `userId`; without `until`, not a tester.
    func answer(until: Date?, userId: String?) {
        locked {
            guard let userId, userId == self.userId else { return }
            let time = now()
            guard let until, until > time else {
                drop()
                return
            }
            let purchases = current()?.purchases ?? []
            state = State(userId: userId, until: until, answeredAt: time, seenAt: time, purchases: purchases)
            save()
        }
    }

    /// The current user, while a tester.
    var tester: String? { locked { current()?.userId } }

    var isActive: Bool { tester != nil }

    var purchases: [Purchase] { locked { current()?.purchases ?? [] } }

    /// The simulated access, for `getSubscription()`.
    var subscription: Subscription? {
        locked {
            guard let state = current(), let last = state.purchases.last else { return nil }
            return Subscription(
                productId: last.productId,
                status: .active,
                expiresAt: ISO8601DateFormatter().string(from: state.until),
                platform: .ios,
                autoRenewEnabled: false,
                inGracePeriod: false
            )
        }
    }

    /// `false` when `buyer` is not, or no longer, the tester.
    @discardableResult
    func record(_ productId: String, isTrial: Bool, buyer: String) -> Bool {
        locked {
            guard var state = current(), state.userId == buyer else { return false }
            state.purchases.removeAll { $0.productId == productId }
            state.purchases.append(Purchase(productId: productId, isTrial: isTrial))
            self.state = state
            return true
        }
    }

    func clearPurchases() {
        locked { () -> Void in state?.purchases = [] }
    }

    /// The tester's choice in place of the store's answer. No access is kept for a consumable, as in
    /// the store, nor for who stopped being the tester meanwhile.
    func purchase(
        _ storeProductId: String, isConsumable: Bool, buyer: String, ask: () async -> TestPurchaseChoice
    ) async -> PaywallPurchaseStatus {
        while true {
            let choice = await ask()
            switch choice {
            case .purchase, .trial:
                if !isConsumable { record(storeProductId, isTrial: choice == .trial, buyer: buyer) }
                return .purchased
            case .cancel: return .cancelled
            case .fail: return .failed
            case .clear: clearPurchases()
            }
        }
    }

    /// The server drops whatever carries this mark. Never on a session, an install or `identify`.
    static func mark(_ properties: [String: AnyCodable]) -> [String: AnyCodable] {
        var marked = properties
        marked["testMode"] = AnyCodable(true)
        marked["environment"] = AnyCodable("sandbox")
        return marked
    }

    // MARK: - Under the lock

    private func current() -> State? {
        guard var state, state.userId == userId else { return nil }
        let time = now()
        let clock = max(time, state.seenAt)
        guard clock < state.until else {
            drop()
            return nil
        }
        let isSetBack = time < state.seenAt.addingTimeInterval(-Self.clockSlack)
        if isSetBack, clock.timeIntervalSince(state.answeredAt) > Self.maxSilence { return nil }
        state.seenAt = clock
        self.state = state
        if clock.timeIntervalSince(savedAt) >= Self.saveStep { save() }
        return state
    }

    private func drop() {
        guard state != nil else { return }
        state = nil
        save()
    }

    private func save() {
        let data = state.flatMap { try? JSONEncoder().encode($0) }
        let raw = data.map { String(decoding: $0, as: UTF8.self) }
        if let state { savedAt = state.seenAt }
        let previous = writing
        let storage = storage
        writing = Task {
            await previous?.value
            if let raw {
                _ = await storage.secureSet(PaywalloConstants.testModeKey, value: raw)
            } else {
                _ = await storage.secureRemove(PaywalloConstants.testModeKey)
            }
        }
    }
}

/// What the tester chose on the SDK's sheet, in place of the store's.
enum TestPurchaseChoice {
    case purchase, trial, cancel, fail
    /// Forgets the simulated purchases and asks again.
    case clear
}

struct TestModeLabels {
    let banner: String
    let message: String
    let purchase: String
    let trial: String
    let cancel: String
    let fail: String
    let clear: String

    init(language: String) {
        let table: [String]
        switch language.prefix(2).lowercased() {
        case "pt":
            table = [
                "Modo de teste", "Nada será cobrado.", "Simular compra", "Simular teste grátis",
                "Simular cancelamento", "Simular erro", "Limpar compras de teste",
            ]
        case "es":
            table = [
                "Modo de prueba", "No se cobrará nada.", "Simular compra", "Simular prueba gratis",
                "Simular cancelación", "Simular error", "Borrar compras de prueba",
            ]
        default:
            table = [
                "Test mode", "You will not be charged.", "Simulate purchase", "Simulate free trial",
                "Simulate cancellation", "Simulate error", "Clear test purchases",
            ]
        }
        banner = table[0]
        message = table[1]
        purchase = table[2]
        trial = table[3]
        cancel = table[4]
        fail = table[5]
        clear = table[6]
    }
}

extension PresentationDependencies {
    /// The detour of a paywall in test mode, taken before anything else: whatever reaches the store,
    /// the durable queue or the server is replaced here, and every event leaves marked.
    func simulated(
        consumables: Set<String>, ask: @escaping @MainActor (_ storeProductId: String) async -> TestPurchaseChoice
    ) -> PresentationDependencies {
        let testMode = self.testMode
        let send = self.track
        var copy = self
        copy.purchase = { storeId, _, _, buyer in
            await testMode.purchase(storeId, isConsumable: consumables.contains(storeId), buyer: buyer) {
                await ask(storeId)
            }
        }
        copy.restore = { storeIds in testMode.purchases.contains { storeIds.contains($0.productId) } }
        copy.abandonPurchase = {}
        copy.purchaseReceived = { _, _ in }
        copy.onPurchaseApproved = { _ in return {} }
        copy.track = { name, properties in send(name, TestMode.mark(properties)) }
        copy.startedTrial = { storeId in
            guard testMode.purchases.contains(where: { $0.productId == storeId && $0.isTrial }) else { return nil }
            return StartedTrial(id: "test.\(storeId)", endsAt: Date(), isSandbox: true)
        }
        return copy
    }
}
