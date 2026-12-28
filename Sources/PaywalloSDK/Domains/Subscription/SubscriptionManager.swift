import Foundation

#if canImport(StoreKit)
import StoreKit
#endif

public struct SubscriptionManagerConfig {
    public let serverUrl: String
    public let appKey: String
    public var cacheTTL: TimeInterval?
    public var debug: Bool

    public init(serverUrl: String, appKey: String, cacheTTL: TimeInterval? = nil, debug: Bool = false) {
        self.serverUrl = serverUrl
        self.appKey = appKey
        self.cacheTTL = cacheTTL
        self.debug = debug
    }
}

public typealias SubscriptionListener = (SubscriptionStatusResponse) -> Void

public final class SubscriptionManager: @unchecked Sendable {
    private var config: SubscriptionManagerConfig?
    private var apiClient: ApiClient?
    private var cache: SubscriptionCache
    private var listeners: [UUID: SubscriptionListener] = [:]
    /// `userId`, `lastSaleAt`, `answeredKeys` and the refresh in flight are reached from any
    /// thread: under `lock`.
    private let lock = NSLock()
    private var userId: String?
    /// Keys the server answered in this process.
    private var answeredKeys: Set<String> = []
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    /// Until the store notification reaches the server, "inactive" may be wrong.
    private static let saleGraceSeconds: TimeInterval = 10 * 60
    private var lastSaleAt: Date?
    var now: () -> Date = Date.init
    /// Both follow the user and the answers of the server from here.
    var testMode = TestMode()
    var trialReminders = TrialReminders()

    public init(cache: SubscriptionCache = SubscriptionCache()) {
        self.cache = cache
    }

    /// Inject the shared ApiClient so `fetchSubscriptionStatus` uses the global
    /// headers (x-sdk-version, x-sdk-platform, x-sdk-environment) instead of
    /// building its own URLRequest.
    public func setApiClient(_ client: ApiClient) {
        self.apiClient = client
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func key(_ userId: String?) -> String {
        userId ?? "__anonymous__"
    }

    private var currentUserId: String? { locked { userId } }

    /// The cache does not say who is a tester nor that a trial ended.
    var needsFreshStatus: Bool { testMode.isActive || trialReminders.isPending }

    private var cacheKey: String { Self.key(currentUserId) }

    public func initialize(_ config: SubscriptionManagerConfig) {
        self.config = config
        if let ttl = config.cacheTTL {
            Task { await self.cache.setTTL(ttl) }
        }
    }

    public func setUserId(_ userId: String?) {
        let changedUser = locked {
            guard self.userId != userId else { return false }
            // The first id of a launch is not a change of user: its cache stays.
            let changed = self.userId != nil
            self.userId = userId
            if changed {
                lastSaleAt = nil
                answeredKeys = []
            }
            return changed
        }
        testMode.setUser(userId)
        trialReminders.setUser(userId)
        if changedUser { Task { await cache.invalidateAll() } }
    }

    /// From an earlier launch only an "active" that has not lapsed is still an answer.
    private func usable(_ cached: CachedSubscription, _ key: String) -> Bool {
        if locked({ answeredKeys.contains(key) }) { return true }
        return cached.data.hasActiveSubscription
            && !cached.data.isLapsed(confirmedAt: cached.cachedAt, now: now())
    }

    /// Asks the server, unless it already answered in this launch.
    func confirmStatus() async {
        let key = cacheKey
        if locked({ answeredKeys.contains(key) }) { return }
        _ = await getSubscriptionStatus(forceRefresh: true)
    }

    public func hasActiveSubscription(forceRefresh: Bool = false) async -> Bool {
        let status = await getSubscriptionStatus(forceRefresh: forceRefresh)
        return status.hasActiveSubscription
    }

    public func getSubscription(forceRefresh: Bool = false) async -> Subscription? {
        let status = await getSubscriptionStatus(forceRefresh: forceRefresh)
        return status.subscription
    }

    public func getSubscriptionStatus(forceRefresh: Bool = false) async -> SubscriptionStatusResponse {
        guard config != nil else {
            return emptyStatus()
        }

        let userId = currentUserId
        let key = Self.key(userId)
        if !forceRefresh {
            if let cached = await cache.get(key), !cached.isStale, usable(cached, key) {
                return cached.data
            }
        }

        do {
            let status = try await fetchSubscriptionStatus(userId)
            await remember(status, userId: userId)
            return status
        } catch {
            log("Failed to fetch subscription status", error)

            if let cached = await cache.get(key), usable(cached, key) {
                return cached.data
            }

            return emptyStatus()
        }
    }

    /// Fresh cache or server; `nil` when unknown, so an error is never read as "inactive".
    /// A cached "active" that expired since is asked again, and stands if the server is mute.
    func statusIfKnown() async -> ConfirmedSubscription? {
        guard config != nil else { return nil }
        let userId = currentUserId
        let key = Self.key(userId)
        var fallback: ConfirmedSubscription?
        if let cached = await cache.get(key), !cached.isStale, usable(cached, key) {
            let known = ConfirmedSubscription(status: cached.data, confirmedAt: cached.cachedAt)
            let lapsed = cached.data.hasActiveSubscription
                && cached.data.isLapsed(confirmedAt: cached.cachedAt, now: now())
            if !lapsed { return known }
            fallback = known
        }
        guard let status = try? await fetchSubscriptionStatus(userId) else { return fallback }
        let confirmedAt = now()
        await remember(status, userId: userId)
        return ConfirmedSubscription(status: status, confirmedAt: confirmedAt)
    }

    /// Last answer on disk, however old. Not for deciding access: see `statusIfKnown`.
    func savedStatus() async -> ConfirmedSubscription? {
        guard let cached = await cache.get(cacheKey) else { return nil }
        return ConfirmedSubscription(status: cached.data, confirmedAt: cached.cachedAt)
    }

    /// `userId`: who the answer is about. One that arrives after the user changed is dropped.
    private func remember(_ status: SubscriptionStatusResponse, userId: String?) async {
        let key = Self.key(userId)
        let keep = locked {
            guard self.userId == userId else { return false }
            if !status.hasActiveSubscription, let lastSaleAt,
               now().timeIntervalSince(lastSaleAt) < Self.saleGraceSeconds {
                return false
            }
            answeredKeys.insert(key)
            return true
        }
        guard keep else { return }
        await cache.set(key, data: status)
        notifyListeners(status)
    }

    /// Replaced in tests: the real one opens the Apple sign-in sheet.
    var syncStore: @Sendable () async throws -> Void = {
        #if canImport(StoreKit)
        if #available(iOS 15.0, macOS 12.0, *) { try await AppStore.sync() }
        #endif
    }

    public func restorePurchases() async throws -> SubscriptionStatusResponse {
        guard config != nil else {
            throw SessionError(code: SessionErrorCode.notInitialized, message: "SubscriptionManager not initialized")
        }

        // Step 1: native StoreKit 2 sync — forces App Store to re-verify entitlements
        // and pushes any missing transactions to Transaction.currentEntitlements.
        do {
            try await syncStore()
            log("AppStore.sync() completed")
        } catch {
            log("AppStore.sync() failed (non-fatal): \(error.localizedDescription)")
        }

        // Step 2: invalidate cache and refresh subscription status from server
        // (combines native restore result with server source-of-truth).
        await cache.invalidate(cacheKey)
        return await getSubscriptionStatus(forceRefresh: true)
    }

    private func log(_ message: String) {
        guard config?.debug == true else { return }
        print("[Paywallo:Subscription] \(message)")
    }

    /// Drops the cached status. The server may not know the purchase yet, so an "inactive"
    /// answer in the next 10 minutes is not cached.
    public func onPurchaseComplete() async {
        locked { lastSaleAt = now() }
        await refresh()
    }

    /// Re-reads the status after something that does not make "inactive" suspicious. Calls
    /// that arrive while one is running share a single further request.
    func refresh() async {
        let task = locked { () -> Task<Void, Never> in
            if let running = refreshTask {
                refreshAgain = true
                return running
            }
            let task = Task { await self.runRefresh() }
            refreshTask = task
            return task
        }
        await task.value
    }

    var isRefreshing: Bool { locked { refreshTask != nil } }

    private func runRefresh() async {
        repeat {
            let userId = currentUserId
            await cache.invalidate(Self.key(userId))
            if let status = try? await fetchSubscriptionStatus(userId) {
                await remember(status, userId: userId)
            }
        } while locked({
            guard refreshAgain else {
                refreshTask = nil
                return false
            }
            refreshAgain = false
            return true
        })
    }

    @discardableResult
    public func addListener(_ listener: @escaping SubscriptionListener) -> () -> Void {
        let id = UUID()
        listeners[id] = listener
        return { [weak self] in
            self?.listeners.removeValue(forKey: id)
        }
    }

    // MARK: - Private

    private func fetchSubscriptionStatus(_ userId: String?) async throws -> SubscriptionStatusResponse {
        guard config != nil else {
            return emptyStatus()
        }
        let status = try await requestSubscriptionStatus(userId)
        if currentUserId == userId {
            testMode.answer(until: status.testModeUntil, userId: userId)
            trialReminders.note(state: status.subscriptionState)
        }
        return status
    }

    private func requestSubscriptionStatus(_ userId: String?) async throws -> SubscriptionStatusResponse {
        // Prefer ApiClient so the global SDK headers (x-sdk-version, x-sdk-platform,
        // x-sdk-environment) are always included in the request.
        if let client = apiClient {
            let encoded = userId.flatMap { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) }
            return try await client.getSubscriptionStatus(distinctId: encoded)
        }

        // Fallback: build request manually when ApiClient is not yet injected.
        guard let config = config else { return emptyStatus() }
        var urlString = "\(config.serverUrl)/sdk/purchases/status"
        if let userId = userId {
            let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? userId
            urlString += "?distinctId=\(encoded)"
        }
        guard let url = URL(string: urlString) else {
            throw SessionError(code: SessionErrorCode.restoreFailed, message: "Invalid URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.appKey, forHTTPHeaderField: "X-App-Key")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw SessionError(
                code: SessionErrorCode.restoreFailed,
                message: "Failed to fetch subscription status: \(statusCode)"
            )
        }
        let envelope = try JSONDecoder().decode(V2Envelope<SubscriptionStatusResponse>.self, from: data)
        return envelope.data
    }

    private func emptyStatus() -> SubscriptionStatusResponse {
        SubscriptionStatusResponse(hasActiveSubscription: false, subscription: nil)
    }

    private func notifyListeners(_ status: SubscriptionStatusResponse) {
        for listener in listeners.values {
            listener(status)
        }
    }

    private func log(_ message: String, _ error: Error? = nil) {
        guard config?.debug == true else { return }
        if let error = error {
            print("[Paywallo:Subscription] \(message): \(error)")
        } else {
            print("[Paywallo:Subscription] \(message)")
        }
    }
}
