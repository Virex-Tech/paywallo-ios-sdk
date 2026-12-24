import XCTest
@testable import PaywalloSDK

// MARK: - Spy

private final class IAPSpyBatcher: EventBatcherProtocol {
    var calls: [(name: String, properties: [String: AnyCodable], priority: EventPriority, timestamp: TimeInterval?)] = []
    /// Shared ordering log so a test can assert finish-after-emit.
    var timeline: [String] = []

    func enqueue(name: String, properties: [String: AnyCodable], priority: EventPriority, timestamp: TimeInterval?) {
        calls.append((name: name, properties: properties, priority: priority, timestamp: timestamp))
        timeline.append("emit:\(properties["type"]?.value as? String ?? name)")
    }

    func flush() async {}
    func dispose() {}
}

// MARK: - Tests

/// The server validation route is gone: the verified StoreKit transaction is the proof.
final class IAPValidationTests: XCTestCase {

    private var service: IAPService!
    private var spy: IAPSpyBatcher!
    private var queue: PendingRetry!
    private var ledger: PurchaseLedger!
    private var storage: NativeStorage!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "iap-tests-\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        queue = PendingRetry(storage: storage, storageKey: "pending")
        ledger = PurchaseLedger(storage: storage)
        spy = IAPSpyBatcher()
        service = makeService()
        // The startup migration must not race the items a test queues.
        await service.legacyMigration?.value
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeService(distinctId: String = "distinct_1") -> IAPService {
        let api = ApiClient(serverUrl: "https://api.test.com", appKey: "pk_test_key")
        let service = IAPService(apiClient: api, debug: false, ledger: ledger, retryQueue: queue)
        service.setTransactionEmitter(
            TransactionEmitter(batcher: spy, productProvider: { _ in nil }, distinctIdProvider: { distinctId })
        )
        return service
    }

    private func jws(_ payload: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let body = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJFUzI1NiJ9.\(body).sig"
    }

    private func legacyBody(_ transactionId: String, receipt: String = "jws_blob") -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "platform": "ios",
            "receipt_data": receipt,
            "product_id": "com.test.pro",
            "transaction_id": transactionId,
            "price_local": 9.99,
            "currency": "BRL",
            "country": "BR",
        ])
    }

    private func value<T>(_ key: String, _ index: Int = 0) -> T? {
        spy.calls[index].properties[key]?.value as? T
    }

    // MARK: - Settlement

    func testSettle_emitsThenFinishes() async {
        let sale = SaleFacts(productId: "com.test.pro", transactionId: "t1", price: 9.99, currency: "BRL")

        await service.settle(sale, paywallId: "pw", variantId: "v") { [spy] in spy?.timeline.append("finish") }

        XCTAssertEqual(spy.timeline, ["emit:completed", "finish"])
        XCTAssertEqual(value("tx_id"), "t1")
        XCTAssertEqual(value("amount"), 9.99)
        XCTAssertEqual(value("paywall_id"), "pw")
        XCTAssertEqual(value("variant_id"), "v")
    }

    func testSettle_freeTrial_isTrialStartedWithZeroAmountAndFullPrice() async {
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 0, currency: "BRL", isFreeTrial: true, fullPrice: 39.9)

        await service.settle(sale, paywallId: nil, variantId: nil) {}

        XCTAssertEqual(value("type"), "trial_started")
        XCTAssertEqual(value("amount"), 0.0)
        XCTAssertEqual(value("full_price"), 39.9)
        XCTAssertEqual(value("currency"), "BRL")
    }

    func testSettle_sameTransactionTwice_emitsOnce_evenAfterRelaunch() async {
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "USD")
        await service.settle(sale, paywallId: nil, variantId: nil) {}

        ledger = PurchaseLedger(storage: storage)
        await makeService().settle(sale, paywallId: nil, variantId: nil) {}

        XCTAssertEqual(spy.calls.count, 1)
    }

    func testSettle_withoutDistinctId_keepsTransactionUnfinished() async {
        var finished = false
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "USD")

        await makeService(distinctId: "").settle(sale, paywallId: nil, variantId: nil) { finished = true }

        XCTAssertFalse(finished)
        XCTAssertFalse(ledger.wasEmitted("t1"))
    }

    // MARK: - Pending x cancelled

    func testPendingPurchase_emitsNothingAndKeepsIntent() {
        ledger.recordIntent("p")

        let result = service.failed(PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase), productId: "p", paywallId: nil)

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.pending)
        XCTAssertNil(result.error)
        XCTAssertTrue(spy.calls.isEmpty)
        XCTAssertTrue(ledger.matchesIntent(productId: "p", purchaseDate: Date()))
    }

    func testCancelledPurchase_keepsIntentForAnHour() {
        ledger.recordIntent("p")

        let result = service.failed(PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled), productId: "p", paywallId: nil)

        XCTAssertEqual(result.error?.userCancelled, true)
        XCTAssertTrue(ledger.matchesIntent(productId: "p", purchaseDate: Date()))
        XCTAssertFalse(ledger.matchesIntent(productId: "p", purchaseDate: Date(timeIntervalSinceNow: 2 * 3600)))
    }

    func testIntent_doesNotMatchAnOlderTransaction() {
        ledger.recordIntent("p")
        XCTAssertFalse(ledger.matchesIntent(productId: "p", purchaseDate: Date(timeIntervalSinceNow: -3600)))
        XCTAssertFalse(ledger.matchesIntent(productId: "other", purchaseDate: Date()))
    }

    // MARK: - Old validation queue

    func testMigration_turnsQueuedAndDeadLetterValidationsIntoSales() async {
        await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t1"), headers: [:])
        let dead = await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t2"), headers: [:])
        await queue.markDeadLetter(dead!)
        await queue.save(url: "/sdk/ingest/batch", body: Data("{}".utf8), headers: [:])

        await service.migrateLegacyValidations()

        XCTAssertEqual(spy.calls.compactMap { $0.properties["tx_id"]?.value as? String }.sorted(), ["t1", "t2"])
        XCTAssertEqual(value("amount"), 9.99)
        XCTAssertEqual(value("currency"), "BRL")
        let left = await queue.snapshot()
        XCTAssertEqual(left.map(\.url), ["/sdk/ingest/batch"])
        XCTAssertTrue(ledger.wasEmitted("t1"), "the redelivered transaction must be finished")
    }

    func testMigration_readsTrialAndDateFromTheSignedTransaction() async {
        let receipt = jws(["price": 0, "offerDiscountType": "FREE_TRIAL", "purchaseDate": 1_700_000_000_000])
        await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t1", receipt: receipt), headers: [:])

        await service.migrateLegacyValidations()
        await service.migrateLegacyValidations()

        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(value("type"), "trial_started")
        XCTAssertEqual(value("amount"), 0.0)
        XCTAssertEqual(value("full_price"), 9.99)
        XCTAssertEqual(spy.calls[0].timestamp, 1_700_000_000_000)
    }

    func testMigration_alreadyEmittedSale_isOnlyRemoved() async {
        ledger.markEmitted("t1")
        await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t1"), headers: [:])

        await service.migrateLegacyValidations()

        XCTAssertTrue(spy.calls.isEmpty)
        let left = await queue.snapshot()
        XCTAssertTrue(left.isEmpty)
    }

    func testMigration_withoutDistinctId_keepsTheItem() async {
        let anonymous = makeService(distinctId: "")
        await anonymous.legacyMigration?.value
        await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t1"), headers: [:])

        await anonymous.migrateLegacyValidations()

        let left = await queue.snapshot()
        XCTAssertEqual(left.count, 1)
    }

    func testRetryQueue_neverRepostsOldValidations() async {
        await queue.save(url: "/sdk/purchases/validate", body: legacyBody("t1"), headers: [:])
        var posted: [String] = []
        await queue.setPosterForTesting { url, _, _ in
            posted.append(url)
            return (false, 0)
        }

        await queue.process()

        XCTAssertTrue(posted.isEmpty)
        let left = await queue.snapshot()
        XCTAssertEqual(left.count, 1)
    }
}
