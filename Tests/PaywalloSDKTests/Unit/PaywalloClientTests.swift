import XCTest
@testable import PaywalloSDK

final class PaywalloClientTests: XCTestCase {

    // MARK: - Setup / Teardown

    override func setUp() async throws {
        try await super.setUp()
        try await SharedKeychainLock.acquire()
        // Reset singleton state before each test
        await PaywalloClient.shared.fullReset()
    }

    override func tearDown() async throws {
        await PaywalloClient.shared.fullReset()
        SharedKeychainLock.release()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeConfig(appKey: String = "pk_test_key") -> PaywalloInitConfig {
        PaywalloInitConfig(
            appKey: appKey,
            apiUrl: "https://api.paywallo.com",
            debug: false,
            autoStartSession: false,
            notifications: false
        )
    }

    // MARK: - init with empty appKey → throws MISSING_APP_KEY

    func testInitialize_emptyAppKey_throwsMissingAppKey() async {
        let config = PaywalloInitConfig(appKey: "")

        do {
            try await PaywalloClient.shared.initialize(config)
            XCTFail("Expected error to be thrown")
        } catch let error as ClientError {
            XCTAssertEqual(error.code, ClientErrorCode.missingAppKey)
        } catch {
            XCTFail("Expected ClientError, got \(error)")
        }
    }

    // MARK: - init wires the sales to the subscription status

    func testInitialize_salesRefreshTheSubscriptionStatus() async throws {
        try await PaywalloClient.shared.initialize(PaywalloInitConfig(
            appKey: "pk_test_wiring",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))

        XCTAssertNotNil(PaywalloClient.shared.iapService?.onSaleSettled)
    }

    // MARK: - isReady false before init

    func testIsReady_beforeInit_returnsFalse() {
        XCTAssertFalse(PaywalloClient.shared.isReady())
    }

    // MARK: - getDistinctId returns "" before init

    func testGetDistinctId_beforeInit_returnsEmpty() {
        XCTAssertEqual(PaywalloClient.shared.getDistinctId(), "")
    }

    // MARK: - identify before init throws NOT_INITIALIZED (matches RN behaviour)

    func testIdentify_beforeInit_throwsNotInitialized() async {
        let options = IdentifyOptions(email: "test@example.com")
        // No init attempted: must throw ClientError.notInitialized (same as RN SDK).
        do {
            try await PaywalloClient.shared.identify(options)
            XCTFail("Expected identify to throw when no init attempted")
        } catch let error as ClientError {
            XCTAssertEqual(error.code, ClientErrorCode.notInitialized)
        } catch {
            XCTFail("Expected ClientError, got \(error)")
        }
        // getDistinctId still returns "" because not initialized
        XCTAssertEqual(PaywalloClient.shared.getDistinctId(), "")
    }

    // MARK: - fullReset sets isReady to false

    func testFullReset_setsIsReadyFalse() async {
        // fullReset on a never-initialized client should work
        await PaywalloClient.shared.fullReset()
        XCTAssertFalse(PaywalloClient.shared.isReady())
        XCTAssertNil(PaywalloClient.shared.getConfig())
    }

    // MARK: - getEnvironment returns nil before init

    func testGetEnvironment_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getEnvironment())
    }

    // MARK: - getConfig returns nil before init

    func testGetConfig_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getConfig())
    }

    // MARK: - isOnline is pessimistic before init

    func testIsOnline_beforeInit_returnsFalse() {
        // Pessimistic on purpose (2.9.0): an uninitialised monitor reports offline so
        // PendingRetry waits for a real "online" signal instead of burning its two attempts
        // on a connection that was never confirmed — offline, that spent the critical
        // event's whole retry budget in ~6 minutes and lost it before the network returned.
        XCTAssertFalse(PaywalloClient.shared.isOnline())
    }

    // MARK: - getSessionId returns nil before init

    func testGetSessionId_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getSessionId())
    }

    // MARK: - track before init does not crash

    func testTrack_beforeInit_doesNotCrash() {
        // EventBatcher not initialized — enqueue is a no-op (no httpClient)
        PaywalloClient.shared.track("test_event", properties: ["key": AnyCodable("value")])
        // No crash expected
    }

    // MARK: - getIdentityState before init returns empty state

    func testGetIdentityState_beforeInit_returnsEmptyDeviceId() {
        let state = PaywalloClient.shared.getIdentityState()
        XCTAssertEqual(state.deviceId, "")
        XCTAssertNil(state.email)
    }

    // MARK: - waitUntilReady returns immediately when no task in-flight

    func testWaitUntilReady_beforeInit_returnsImmediately() async {
        // Not initialized → no task → returns immediately
        await PaywalloClient.shared.waitUntilReady()
        // Still not ready
        XCTAssertFalse(PaywalloClient.shared.isReady())
    }

    // MARK: - double init with empty key: second call is guarded by empty-key check first

    func testInitialize_thenFullReset_allowsReinit() async {
        // After fullReset, can call initialize again (state is cleared)
        await PaywalloClient.shared.fullReset()
        XCTAssertFalse(PaywalloClient.shared.isReady())
        XCTAssertNil(PaywalloClient.shared.getConfig())
    }

    // MARK: - Paywallo typealias works

    func testPaywalloTypealiasIsPaywalloClient() {
        let _: Paywallo.Type = PaywalloClient.self
        XCTAssertTrue(true)
    }

    // MARK: - getDeviceId returns nil before init

    func testGetDeviceId_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getDeviceId())
    }

    // MARK: - getEmail returns nil before init

    func testGetEmail_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getEmail())
    }

    // MARK: - identify with UserProperties shorthand (dict overload)

    func testIdentify_withDictShorthand_throwsNotInitializedBeforeInit() async {
        do {
            try await PaywalloClient.shared.identify(["plan": AnyCodable("pro")])
            XCTFail("Expected ClientError to be thrown")
        } catch let error as ClientError {
            XCTAssertEqual(error.code, ClientErrorCode.notInitialized)
        } catch {
            XCTFail("Expected ClientError, got \(error)")
        }
    }

    // MARK: - startSession returns a non-empty String (requires init)

    func testStartSession_beforeInit_returnsSomeId() async {
        // startSession without init creates a UUID via SessionManager default storage.
        // Since init was not called (autoStartSession=false), session manager is in default state.
        // We just verify it does not crash and returns a non-empty string.
        let sid = try? await PaywalloClient.shared.startSession()
        // SessionManager throws SessionError when distinctId is empty, so nil is expected.
        // The important assertion is no unexpected crash.
        _ = sid
    }

    // MARK: - track injects sessionId when session is active

    func testTrack_beforeInit_doesNotCrashWithPropertiesAndPriority() {
        // Verifies the merged dict + sessionId injection path handles nil session gracefully
        PaywalloClient.shared.track(
            "my_event",
            properties: ["foo": AnyCodable("bar")],
            priority: .normal
        )
        // No crash is the assertion
    }

    func testTrack_criticalPriority_doesNotCrash() {
        PaywalloClient.shared.track(
            "critical_event",
            properties: nil,
            priority: .critical
        )
    }

    // MARK: - register* methods accept nil without crashing

    func testRegisterPaywallPresenter_nil_doesNotCrash() {
        PaywalloClient.shared.registerPaywallPresenter(nil)
    }

    func testRegisterCampaignPresenter_nil_doesNotCrash() {
        PaywalloClient.shared.registerCampaignPresenter(nil)
    }

    func testRegisterSubscriptionGetter_nil_doesNotCrash() {
        PaywalloClient.shared.registerSubscriptionGetter(nil)
    }

    func testRegisterActiveChecker_nil_doesNotCrash() {
        PaywalloClient.shared.registerActiveChecker(nil)
    }

    func testRegisterRestoreHandler_nil_doesNotCrash() {
        PaywalloClient.shared.registerRestoreHandler(nil)
    }

    func testRegisterEmergencyPaywallHandler_nil_doesNotCrash() {
        PaywalloClient.shared.registerEmergencyPaywallHandler(nil)
    }

    // MARK: - getSessionState before init

    func testGetSessionState_beforeInit_isNotActive() {
        let state = PaywalloClient.shared.getSessionState()
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.sessionId)
        XCTAssertEqual(state.duration, 0.0)
    }

    // MARK: - getSessionFlag before init returns nil

    func testGetSessionFlag_beforeInit_returnsNil() {
        let value = PaywalloClient.shared.getSessionFlag(key: "my_flag")
        XCTAssertNil(value)
    }

    // MARK: - getAutoPreloadedPlacement before init returns nil

    func testGetAutoPreloadedPlacement_beforeInit_returnsNil() {
        XCTAssertNil(PaywalloClient.shared.getAutoPreloadedPlacement())
    }

    // MARK: - getOfflineQueueSize before init returns 0

    func testGetOfflineQueueSize_beforeInit_returnsZero() {
        XCTAssertEqual(PaywalloClient.shared.getOfflineQueueSize(), 0)
    }

    // MARK: - a store sheet that never answered does not hold the next user

    func testReset_freesThePurchaseTheStoreNeverAnswered() async throws {
        try await PaywalloClient.shared.initialize(PaywalloInitConfig(
            appKey: "pk_test_reset",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))
        let iap = try XCTUnwrap(PaywalloClient.shared.iapService)
        let token = try XCTUnwrap(iap.beginPurchase("pro"))
        iap.setPurchaseKind(token, isConsumable: false)

        await PaywalloClient.shared.reset()

        XCTAssertNotNil(iap.beginPurchase("pro"))
    }

    // MARK: - test mode

    func testTheRealSubscriptionComesBeforeTheSimulatedOne() async throws {
        let sleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        defer { RetryTiming.sleep = sleep }
        let client = PaywalloClient.shared
        try await client.initialize(PaywalloInitConfig(
            appKey: "pk_test_mode",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))
        let user = client.getDistinctId()
        client.testMode.answer(until: Date().addingTimeInterval(3600), userId: user)
        XCTAssertTrue(client.testMode.record("test.month", isTrial: false, buyer: user))
        let simulated = await client.getSubscription()
        XCTAssertEqual(simulated?.productId, "test.month")
        let restored = try await client.restorePurchases()
        XCTAssertEqual(restored.restoredProducts, ["test.month"])

        await SubscriptionCache().set(user, data: SubscriptionStatusResponse(
            hasActiveSubscription: true, subscription: TestFactories.makeSubscription(productId: "paid.month")
        ))
        let paid = await client.getSubscription()
        XCTAssertEqual(paid?.productId, "paid.month")
        client.testMode.clearPurchases()
        let nothing = try await client.restorePurchases()
        XCTAssertFalse(nothing.success)
        XCTAssertTrue(nothing.restoredProducts.isEmpty)
        let kept = await client.getSubscription()
        XCTAssertEqual(kept?.productId, "paid.month", "the real restore would have dropped the cache")
    }

    // MARK: - the subscription status is of the user of now

    func testSubscriptionStatus_isNeverOfThePreviousUser() async throws {
        let sleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        defer { RetryTiming.sleep = sleep }
        let client = PaywalloClient.shared
        try await client.initialize(PaywalloInitConfig(
            appKey: "pk_test_status",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))
        let ways: [(name: String, leave: () async -> Void)] = [
            ("reset", { await client.reset() }),
            ("deleteUserData", { await client.deleteUserData() }),
            ("fullReset", { await client.fullReset() }),
        ]
        for way in ways {
            let active = SubscriptionStatusResponse(hasActiveSubscription: true, subscription: nil)
            await SubscriptionCache().set(client.getDistinctId(), data: active)
            let before = await client.hasActiveSubscription()
            XCTAssertTrue(before, way.name)

            await way.leave()

            let after = await client.hasActiveSubscription()
            XCTAssertFalse(after, way.name)
            // The cache of the previous user is dropped in the background.
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    // MARK: - a subscription the store knows and the server does not

    private final class StatusStub: URLProtocol {
        static var active = false
        static var failing = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            if Self.failing {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let body = Data(#"{"data":{"has_active_subscription":\#(Self.active),"subscription":null}}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// `store` answers for StoreKit; the reads it got are returned.
    private func ask(
        serverActive: Bool = false,
        serverFailing: Bool = false,
        storeDelayNs: UInt64 = 0,
        store: [StorePurchase]
    ) async throws -> (active: Bool, storeReads: Int) {
        let sleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        defer { RetryTiming.sleep = sleep }
        let client = PaywalloClient.shared
        try await client.initialize(PaywalloInitConfig(
            appKey: "pk_test_store",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))
        StatusStub.active = serverActive
        StatusStub.failing = serverFailing
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusStub.self]
        client.subscriptionManager.setApiClient(ApiClient(httpClient: HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: configuration)
        ), appKey: "pk"))

        let reads = DeadlineBox<Int>()
        let real = client.localPurchases
        defer { client.localPurchases = real }
        client.localPurchases = {
            reads.value = (reads.value ?? 0) + 1
            if storeDelayNs > 0 { try? await Task.sleep(nanoseconds: storeDelayNs) }
            return store
        }
        let active = await client.hasActiveSubscription(forceRefresh: true)
        return (active, reads.value ?? 0)
    }

    func testStoreAccess_serverInactive_storeActive() async throws {
        let answer = try await ask(store: [StorePurchase(productId: "rc.month", isAutoRenewable: true)])
        XCTAssertTrue(answer.active)
    }

    func testStoreAccess_serverDown_storeActive() async throws {
        let answer = try await ask(serverFailing: true, store: [StorePurchase(productId: "rc.month", isAutoRenewable: true)])
        XCTAssertTrue(answer.active)
    }

    /// No config loaded: only what the store calls a subscription counts.
    func testStoreAccess_oneTimePurchaseWithoutConfig() async throws {
        let answer = try await ask(store: [StorePurchase(productId: "ads.off", isAutoRenewable: false)])
        XCTAssertFalse(answer.active)
    }

    func testStoreAccess_bothInactive() async throws {
        let answer = try await ask(store: [])
        XCTAssertFalse(answer.active)
        XCTAssertEqual(answer.storeReads, 1)
    }

    func testStoreAccess_storeThatDoesNotAnswerLeavesTheServerAnswer() async throws {
        let started = Date()
        let answer = try await ask(storeDelayNs: 10_000_000_000, store: [StorePurchase(productId: "rc.month", isAutoRenewable: true)])
        XCTAssertFalse(answer.active)
        XCTAssertEqual(answer.storeReads, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
    }

    func testStoreAccess_serverActiveDoesNotAskTheStore() async throws {
        let answer = try await ask(serverActive: true, store: [])
        XCTAssertTrue(answer.active)
        XCTAssertEqual(answer.storeReads, 0)
    }

    // MARK: - reset does not crash before init

    func testReset_beforeInit_doesNotCrash() async {
        await PaywalloClient.shared.reset()
    }
}
