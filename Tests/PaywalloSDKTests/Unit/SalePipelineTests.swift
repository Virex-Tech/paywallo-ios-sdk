import XCTest
@testable import PaywalloSDK

private final class IngestStub: URLProtocol {
    static let lock = NSLock()
    static var status = 200
    static var posts: [(path: String, key: String?, body: Data)] = []

    static func reset(status: Int) {
        lock.lock()
        defer { lock.unlock() }
        self.status = status
        posts = []
    }

    static func recorded() -> [(path: String, key: String?, body: Data)] {
        lock.lock()
        defer { lock.unlock() }
        return posts
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.lock.lock()
        Self.posts.append((request.url!.path, request.value(forHTTPHeaderField: "X-App-Key"), body))
        let status = Self.status
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// From the sale to the body on the wire, with the real `EventBatcher` and `PendingRetry`.
final class SalePipelineTests: XCTestCase {
    private var storage: NativeStorage!
    private var queue: PendingRetry!
    private var suite = ""
    private var sleep: ((Int) async -> Void)!

    override func setUp() async throws {
        try await super.setUp()
        suite = "pipeline-\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        queue = PendingRetry(storage: storage, storageKey: "pending")
        sleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        RetryCircuitBreaker.shared.reset()
    }

    override func tearDown() async throws {
        RetryTiming.sleep = sleep
        RetryCircuitBreaker.shared.reset()
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeApi(appKey: String = "pk_now") -> ApiClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IngestStub.self]
        let http = HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: configuration)
        )
        return ApiClient(httpClient: http, appKey: appKey)
    }

    private func makeService(_ api: ApiClient, _ batcher: EventBatcher) -> IAPService {
        let service = IAPService(
            apiClient: api, debug: false, ledger: PurchaseLedger(storage: storage), retryQueue: queue
        )
        service.setTransactionEmitter(
            TransactionEmitter(batcher: batcher, productProvider: { _ in nil }, distinctIdProvider: { "current" })
        )
        return service
    }

    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timeout")
    }

    private func sale() -> SaleFacts {
        var sale = SaleFacts(productId: "pro", transactionId: "t1", price: 9.9, currency: "BRL")
        sale.distinctId = "buyer"
        sale.priceFromStore = true
        return sale
    }

    private func assertSaleBody(_ body: Data, line: UInt = #line) throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any], line: line)
        let context = try XCTUnwrap(json["context"] as? [String: Any], line: line)
        let events = try XCTUnwrap(json["events"] as? [[String: Any]], line: line)
        let event = try XCTUnwrap(events.first, line: line)
        let payload = try XCTUnwrap(event["payload"] as? [String: Any], line: line)
        XCTAssertEqual(events.count, 1, line: line)
        XCTAssertEqual(context["distinct_id"] as? String, "buyer", line: line)
        XCTAssertEqual(event["name"] as? String, "transaction", line: line)
        XCTAssertEqual(event["id"] as? String, deterministicUUID("transaction:completed:t1"), line: line)
        XCTAssertEqual(payload["type"] as? String, "completed", line: line)
        XCTAssertEqual(payload["tx_id"] as? String, "t1", line: line)
        XCTAssertEqual(payload["product_id"] as? String, "pro", line: line)
        XCTAssertEqual(payload["amount"] as? Double, 9.9, line: line)
        XCTAssertEqual(payload["currency"] as? String, "BRL", line: line)
        XCTAssertEqual(payload["price_source"] as? String, "store", line: line)
        XCTAssertEqual(payload["paywall_id"] as? String, "pw", line: line)
        XCTAssertEqual(payload["variant_id"] as? String, "v", line: line)
    }

    func testSaleIsOnDiskBeforeTheFinishAndPostedAsItWasBuilt() async throws {
        IngestStub.reset(status: 503)
        let api = makeApi()
        // The app's context names whoever is signed in now, not the buyer.
        api.setEventContextProvider {
            var context = IngestContext()
            context.distinctId = "current"
            return context
        }
        let batcher = EventBatcher()
        batcher.connect(to: api, queue: queue, distinctIdProvider: { "current" })
        var onDiskAtFinish = 0
        let queue = queue!

        await makeService(api, batcher).settle(sale(), paywallId: "pw", variantId: "v") {
            onDiskAtFinish = await queue.snapshot().filter { $0.durable == true }.count
        }

        XCTAssertEqual(onDiskAtFinish, 1)
        await until { await queue.snapshot().first?.inFlight == false }
        let kept = await queue.snapshot()
        try assertSaleBody(XCTUnwrap(kept.first?.body))
        try assertSaleBody(XCTUnwrap(IngestStub.recorded().first?.body))
        XCTAssertEqual(IngestStub.recorded().first?.path, EventBatcher.v2BatchEndpoint)
        withExtendedLifetime(api) {}
    }

    func testDeliveredSaleLeavesTheQueue() async throws {
        IngestStub.reset(status: 200)
        let api = makeApi()
        let batcher = EventBatcher()
        batcher.connect(to: api, queue: queue)

        await makeService(api, batcher).settle(sale(), paywallId: "pw", variantId: "v") {}

        let queue = queue!
        await until { await queue.size() == 0 }
        try assertSaleBody(XCTUnwrap(IngestStub.recorded().first?.body))
        withExtendedLifetime(api) {}
    }

    func testRejectedSale_staysInTheQueueWithoutBecomingADeadLetter() async throws {
        IngestStub.reset(status: 400)
        let api = makeApi()

        let safe = await api.postDurably(url: "/sdk/ingest/batch", payload: Data("{}".utf8), label: "s", queue: queue)

        XCTAssertTrue(safe)
        let queue = queue!
        await until { await queue.snapshot().first?.inFlight == false }
        let item = await queue.snapshot().first
        XCTAssertEqual(item?.durable, true)
        XCTAssertNil(item?.deadLetter)
        withExtendedLifetime(api) {}
    }

    func testServiceOnItsOwn_recordsTheSaleInTheDurableQueue() async throws {
        IngestStub.reset(status: 503)
        let api = makeApi()
        let service = IAPService(
            apiClient: api, debug: false, ledger: PurchaseLedger(storage: storage), retryQueue: queue
        )
        var sale = sale()
        sale.distinctId = "buyer"

        let sent = await service.makeDefaultEmitter().emitSale(sale, paywallId: nil, variantId: nil)

        XCTAssertTrue(sent)
        let durable = await queue.snapshot().filter { $0.durable == true }
        XCTAssertEqual(durable.count, 1)
        let queue = queue!
        await until { await queue.snapshot().first?.inFlight == false }
        withExtendedLifetime(api) {}
    }

    func testResendUsesTheAppKeyInUseNow() async throws {
        IngestStub.reset(status: 200)
        NetworkMonitor.shared.initialize()
        for _ in 0..<50 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let item = PendingItem(
            id: "a", url: "/sdk/ingest/batch", body: Data("{}".utf8), headers: ["X-App-Key": "pk_old"],
            attempts: 0, nextAt: 0, inFlight: false, deadLetter: nil, durable: true
        )
        storage.set("seeded", value: String(data: try JSONEncoder().encode([item]), encoding: .utf8)!)
        let queue = PendingRetry(storage: storage, storageKey: "seeded")
        let api = makeApi(appKey: "pk_now")
        await queue.setPosterForTesting { url, body, headers in
            await api.repost(url: url, body: body, headers: headers)
        }

        await queue.process()

        XCTAssertEqual(IngestStub.recorded().map(\.key), ["pk_now"])
        let left = await queue.size()
        XCTAssertEqual(left, 0)
    }
}

/// The store may never answer: nothing may hang or charge twice because of it.
final class PurchaseLockTests: XCTestCase {
    private var service: IAPService!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "lock-\(UUID().uuidString)"
        let storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        service = IAPService(
            apiClient: ApiClient(serverUrl: "https://api.test.com", appKey: "pk"), debug: false,
            ledger: PurchaseLedger(storage: storage),
            retryQueue: PendingRetry(storage: storage, storageKey: "pending")
        )
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func hang() {
        service.productLookup = { _ in
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return []
        }
    }

    func testAProductThatNeverArrives_failsAtTheDeadlineAndUnblocks() async {
        hang()
        service.storeTimeoutMs = 100
        let began = Date()

        let first = await service.purchase(productId: "p", distinctId: nil)
        let second = await service.purchase(productId: "p", distinctId: nil)

        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        XCTAssertEqual(first.error?.code, PurchaseErrorCode.storeError)
        XCTAssertEqual(second.error?.code, PurchaseErrorCode.storeError)
    }

    func testOnePurchaseAtATime() async {
        hang()
        service.storeTimeoutMs = 500
        let running = Task { await service.purchase(productId: "p", distinctId: nil) }
        try? await Task.sleep(nanoseconds: 100_000_000)

        let second = await service.purchase(productId: "other", distinctId: nil)

        XCTAssertEqual(second.error?.message, "A purchase is already in progress.")
        _ = await running.value
    }

    func testAbandonedPurchase_freesAllButTheSameConsumable() throws {
        let consumable = try XCTUnwrap(service.beginPurchase("coins"))
        service.abandonPurchase()

        XCTAssertNil(service.beginPurchase("coins"), "it may still be charged")
        let subscription = try XCTUnwrap(service.beginPurchase("pro"))
        service.setPurchaseKind(subscription, isConsumable: false)
        service.abandonPurchase()
        XCTAssertNotNil(service.beginPurchase("pro"), "the App Store does not charge it twice")

        service.endPurchase(consumable)
        XCTAssertNil(service.beginPurchase("coins"), "the late answer does not free the newer purchase")
    }

    func testTheLateAnswerOfTheStore_freesTheAbandonedConsumable() throws {
        let token = try XCTUnwrap(service.beginPurchase("coins"))
        service.abandonPurchase()

        service.endPurchase(token)

        XCTAssertNotNil(service.beginPurchase("coins"))
    }

    func testTheCatalogIsNeverWorthALongWait() async {
        hang()
        let began = Date()

        let product = await service.catalogProduct("p")

        XCTAssertNil(product)
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }

    func testATransactionIsClaimedForFinishingOnce_fromAnyThread() {
        let manager = StoreKitManager()
        let lock = NSLock()
        var claims = 0

        DispatchQueue.concurrentPerform(iterations: 20_000) { index in
            guard manager.claimFinish(UInt64(index % 5_000)) else { return }
            lock.lock()
            claims += 1
            lock.unlock()
        }

        XCTAssertEqual(claims, 5_000)
    }

    func testPurchaseResultBecomesTheStatusOfThePaywall() {
        let cancelled = PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled)
        let failed = PurchaseErrorFactory.create(PurchaseErrorCode.purchaseFailed)

        XCTAssertEqual(PaywallPurchaseStatus(PurchaseResult(success: true)), .purchased)
        XCTAssertEqual(PaywallPurchaseStatus(PurchaseResult(success: false, pending: true)), .pending)
        XCTAssertEqual(PaywallPurchaseStatus(PurchaseResult(success: false, error: cancelled)), .cancelled)
        XCTAssertEqual(PaywallPurchaseStatus(PurchaseResult(success: false, error: failed)), .failed)
    }
}

/// "Inactive" right after a sale is not to be trusted.
final class SubscriptionAfterSaleTests: XCTestCase {
    private final class StatusStub: URLProtocol {
        static var active = false
        static var hits = 0
        static var subscription = "null"
        static var failing = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            Self.hits += 1
            if Self.failing {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let body = Data(#"{"data":{"has_active_subscription":\#(Self.active),"subscription":\#(Self.subscription)}}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var manager: SubscriptionManager!
    private var api: ApiClient!

    override func setUp() async throws {
        try await super.setUp()
        try await SharedKeychainLock.acquire()
        StatusStub.active = false
        StatusStub.hits = 0
        StatusStub.subscription = "null"
        StatusStub.failing = false
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusStub.self]
        api = ApiClient(httpClient: HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: configuration)
        ), appKey: "pk")
        manager = SubscriptionManager()
        manager.initialize(SubscriptionManagerConfig(serverUrl: "https://api.test.com", appKey: "pk"))
        manager.setApiClient(api)
        manager.setUserId("sale-\(UUID().uuidString)")
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    override func tearDown() async throws {
        SharedKeychainLock.release()
        try await super.tearDown()
    }

    func testAnActiveCachedAnswerThatExpiredIsAskedAgain() async {
        StatusStub.active = true
        StatusStub.subscription = #"{"product_id":"p","status":"active","expires_at":"2020-01-01T00:00:00Z","#
            + #""platform":"ios","auto_renew_enabled":true,"in_grace_period":true}"#
        _ = await manager.statusIfKnown()
        _ = await manager.statusIfKnown()
        XCTAssertEqual(StatusStub.hits, 1, "confirmada depois do vencimento: vale por 1 h")

        manager.now = { Date().addingTimeInterval(3601) }
        StatusStub.active = false
        let status = await manager.statusIfKnown()

        XCTAssertEqual(StatusStub.hits, 2)
        XCTAssertEqual(status?.status.hasActiveSubscription, false)
    }

    func testInactiveAfterASale_isNotCached() async {
        await manager.onPurchaseComplete()
        _ = await manager.statusIfKnown()
        _ = await manager.getSubscriptionStatus()
        StatusStub.active = true

        let status = await manager.statusIfKnown()

        XCTAssertEqual(status?.status.hasActiveSubscription, true)
    }

    func testInactiveIsCachedAgainAfterTenMinutes() async {
        await manager.onPurchaseComplete()
        manager.now = { Date().addingTimeInterval(601) }
        _ = await manager.getSubscriptionStatus()
        StatusStub.active = true

        let status = await manager.statusIfKnown()

        XCTAssertEqual(status?.status.hasActiveSubscription, false)
    }

    func testRefundKeepsTheInactiveAnswer() async {
        await manager.refresh()
        StatusStub.active = true

        let status = await manager.statusIfKnown()

        XCTAssertEqual(status?.status.hasActiveSubscription, false)
    }

    private func settled(_ condition: () -> Bool) async throws {
        // Waits for the condition; the limit only stops a test that will never pass.
        for _ in 0..<12_000 where !condition() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition())
    }

    func testASaleRecordedByTheServiceArmsTheWindow() async throws {
        let service = IAPService(apiClient: api, debug: false)
        service.keepFresh(manager)

        service.onSaleSettled?(true)
        try await settled { StatusStub.hits > 0 && !manager.isRefreshing }
        XCTAssertEqual(StatusStub.hits, 1, "the sale refreshes the status")
        StatusStub.active = true

        let status = await manager.statusIfKnown()

        XCTAssertEqual(status?.status.hasActiveSubscription, true)
    }

    func testRefreshesAskedTogetherShareTheRequests() async {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<30 { group.addTask { [manager] in await manager!.refresh() } }
        }

        XCTAssertLessThanOrEqual(StatusStub.hits, 2)
        XCTAssertGreaterThanOrEqual(StatusStub.hits, 1)
    }

    // MARK: - Test mode

    func testTheTestModeFollowsTheAnswersOfTheServer() async {
        manager.testMode = TestMode(storage: MemoryStorage.make())
        manager.setUserId("tester")
        // The device's clock may be years off: what counts is the time left when the server answered.
        StatusStub.subscription = #"null,"testMode":{"until":"2020-01-01T01:00:00.000Z"}},"#
            + #""meta":{"timestamp":"2020-01-01T00:00:00.000Z""#
        let status = await manager.getSubscriptionStatus(forceRefresh: true)
        XCTAssertEqual(status.testModeUntil?.timeIntervalSinceNow ?? 0, 3600, accuracy: 30)
        XCTAssertTrue(manager.testMode.isActive)
        XCTAssertFalse(status.hasActiveSubscription)

        StatusStub.failing = true
        _ = await manager.getSubscriptionStatus(forceRefresh: true)
        XCTAssertTrue(manager.testMode.isActive, "the last answer holds without a network")

        StatusStub.failing = false
        StatusStub.subscription = "null"
        _ = await manager.getSubscriptionStatus(forceRefresh: true)
        XCTAssertFalse(manager.testMode.isActive)
    }

    /// Who became a tester has a valid cache that does not say so.
    func testTheStatusIsConfirmedOncePerLaunchDespiteTheCache() async {
        let user = "confirm-\(UUID().uuidString)"
        StatusStub.active = true
        StatusStub.subscription = subscription(expiring: "2099-01-01T00:00:00Z")
        _ = await launch(user).getSubscriptionStatus()
        let next = launch(user)
        let hits = StatusStub.hits
        _ = await next.hasActiveSubscription()
        XCTAssertEqual(StatusStub.hits, hits, "the cache is still good")

        await next.confirmStatus()
        await next.confirmStatus()
        XCTAssertEqual(StatusStub.hits, hits + 1)
    }

    func testAChangeOfUserEndsTheTestMode() async {
        manager.testMode = TestMode(storage: MemoryStorage.make())
        manager.setUserId("tester")
        StatusStub.subscription = #"null,"testMode":{"until":"2099-01-01T00:00:00Z"}"#
        _ = await manager.getSubscriptionStatus(forceRefresh: true)
        XCTAssertTrue(manager.testMode.record("pro", isTrial: false, buyer: "tester"))
        manager.setUserId(nil)
        XCTAssertNil(manager.testMode.subscription)
    }

    func testAnOddTestModeDoesNotFailTheAnswer() async {
        for value in ["null", "7", "{}", #"{"until":"soon"}"#] {
            StatusStub.active = true
            StatusStub.subscription = #"null,"testMode":\#(value)"#
            let status = await manager.getSubscriptionStatus(forceRefresh: true)
            XCTAssertTrue(status.hasActiveSubscription, value)
            XCTAssertNil(status.testModeUntil, value)
        }
    }

    // MARK: - Across launches

    private func launch(_ user: String) -> SubscriptionManager {
        let next = SubscriptionManager()
        next.initialize(SubscriptionManagerConfig(serverUrl: "https://api.test.com", appKey: "pk"))
        next.setApiClient(api)
        next.setUserId(user)
        return next
    }

    private func subscription(expiring: String) -> String {
        #"{"product_id":"p","status":"active","expires_at":"\#(expiring)","platform":"ios","#
            + #""auto_renew_enabled":true,"in_grace_period":false}"#
    }

    func testTheFirstIdOfALaunchKeepsTheActiveAnswer() async throws {
        let user = "cold-\(UUID().uuidString)"
        StatusStub.active = true
        StatusStub.subscription = subscription(expiring: "2099-01-01T00:00:00Z")
        _ = await launch(user).getSubscriptionStatus()
        StatusStub.failing = true

        let second = launch(user)
        try await Task.sleep(nanoseconds: 100_000_000)
        let known = await second.statusIfKnown()
        let active = await second.hasActiveSubscription()

        XCTAssertEqual(known?.status.hasActiveSubscription, true)
        XCTAssertTrue(active)
    }

    func testAnInactiveOfAnEarlierLaunchIsNoAnswer() async {
        let user = "cold-\(UUID().uuidString)"
        _ = await launch(user).getSubscriptionStatus()
        StatusStub.failing = true

        let known = await launch(user).statusIfKnown()

        XCTAssertNil(known)
    }

    func testTheSubscriptionStateOfAnEarlierLaunchIsKeptWithoutBeingAnAnswer() async {
        let user = "state-\(UUID().uuidString)"
        StatusStub.subscription = #"null,"subscriptionState":"expired""#
        _ = await launch(user).getSubscriptionStatus()
        StatusStub.failing = true

        let next = launch(user)
        let known = await next.statusIfKnown()
        let saved = await next.savedStatus()

        XCTAssertNil(known)
        XCTAssertEqual(saved?.status.subscriptionState, "expired")
    }

    func testAChangeOfUserStillClearsTheCache() async throws {
        let user = "first-\(UUID().uuidString)"
        StatusStub.active = true
        let first = launch(user)
        _ = await first.getSubscriptionStatus()
        first.setUserId("second-\(UUID().uuidString)")
        // The cache is cleared in its own task: wait for it, not for a fixed time.
        for _ in 0..<1_000 {
            guard await SubscriptionCache().get(user) != nil else { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        StatusStub.failing = true

        first.setUserId(user)
        let known = await first.statusIfKnown()

        XCTAssertNil(known)
    }

    func testTheUserChangesWhileStatusesAreRefreshed() async {
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask { [manager] in manager!.setUserId("u\(index % 3)") }
                group.addTask { [manager] in await manager!.onPurchaseComplete() }
                group.addTask { [manager] in _ = await manager!.statusIfKnown() }
            }
        }
    }

    func testUnknownStatusKeepsTheAnswer() throws {
        func decode(_ active: Bool) throws -> SubscriptionStatusResponse {
            try JSONDecoder().decode(SubscriptionStatusResponse.self, from: Data("""
            {"has_active_subscription":\(active),"subscription":{"product_id":"pro","status":"brand_new",
             "expires_at":null,"platform":"ios","auto_renew_enabled":true,"in_grace_period":false}}
            """.utf8))
        }

        XCTAssertEqual(try decode(true).hasActiveSubscription, true)
        XCTAssertEqual(try decode(true).subscription?.productId, "pro")
        XCTAssertEqual(try decode(true).subscription?.status, .active)
        XCTAssertEqual(try decode(false).subscription?.status, .expired)
    }
}
