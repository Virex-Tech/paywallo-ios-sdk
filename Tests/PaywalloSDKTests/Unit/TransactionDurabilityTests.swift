import StoreKit
import XCTest
@testable import PaywalloSDK

private final class DurableSpy: EventBatcherProtocol {
    var sent: [(properties: [String: AnyCodable], distinctId: String, eventId: String)] = []
    var accepts = true

    func enqueue(name: String, properties: [String: AnyCodable], priority: EventPriority, timestamp: TimeInterval?) {}
    func flush() async {}
    func dispose() {}

    func trackDurably(
        name: String,
        properties: [String: AnyCodable],
        timestamp: TimeInterval?,
        distinctId: String,
        eventId: String
    ) async -> Bool {
        if accepts { sent.append((properties, distinctId, eventId)) }
        return accepts
    }

    func values(_ key: String) -> [String] { sent.compactMap { $0.properties[key]?.value as? String } }
}

private final class ReadOnlyStorage: NativeStorage {
    override func set(_ key: String, value: String) -> Bool { false }
}

/// A store transaction is only finished once its event cannot be lost.
final class TransactionDurabilityTests: XCTestCase {
    private var storage: NativeStorage!
    private var queue: PendingRetry!
    private var ledger: PurchaseLedger!
    private var spy: DurableSpy!
    private var service: IAPService!
    private var finished = 0
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "durability-\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        queue = PendingRetry(storage: storage, storageKey: "pending")
        ledger = PurchaseLedger(storage: storage)
        spy = DurableSpy()
        service = makeService(batcher: spy)
        // The startup migration must not race the items a test queues.
        await service.legacyMigration?.value
        finished = 0
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeService(batcher: EventBatcherProtocol) -> IAPService {
        let api = ApiClient(serverUrl: "https://api.test.com", appKey: "pk_test_key")
        let service = IAPService(apiClient: api, debug: false, ledger: ledger, retryQueue: queue)
        service.setTransactionEmitter(
            TransactionEmitter(batcher: batcher, productProvider: { _ in nil }, distinctIdProvider: { "current" })
        )
        return service
    }

    // MARK: - Queue

    private func deliver(status: Int, attempts: Int) async throws -> [PendingItem] {
        let item = PendingItem(
            id: "a", url: "/sdk/v2/events", body: Data("sale".utf8), headers: [:],
            attempts: attempts, nextAt: 0, inFlight: false, deadLetter: nil, durable: true
        )
        storage.set("k", value: String(data: try JSONEncoder().encode([item]), encoding: .utf8)!)
        NetworkMonitor.shared.initialize()
        for _ in 0..<50 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let queue = PendingRetry(storage: storage, storageKey: "k")
        await queue.setPosterForTesting { _, _, _ in (false, status) }
        await queue.process()
        return await queue.snapshot()
    }

    func testTransactionEvent_isNeverDroppedNorDeadLettered() async throws {
        for status in [503, 400] {
            let left = try await deliver(status: status, attempts: 9)
            XCTAssertEqual(left.count, 1, "status \(status)")
            XCTAssertNil(left.first?.deadLetter)
            XCTAssertGreaterThan(left.first?.nextAt ?? 0, Date().timeIntervalSince1970 * 1000)
        }
    }

    func testDurableItems_haveTheirOwnCapAndSurviveEviction() async {
        for _ in 0..<PaywalloConstants.pendingRetryMaxDurableItems {
            let id = await queue.reserve(url: "/e", body: Data(), headers: [:], durable: true)
            XCTAssertNotNil(id)
        }
        let over = await queue.reserve(url: "/e", body: Data(), headers: [:], durable: true)
        XCTAssertNil(over)

        for _ in 0...PaywalloConstants.pendingRetryMaxItems {
            await queue.save(url: "/other", body: Data(), headers: [:])
        }
        let left = await queue.snapshot()
        XCTAssertEqual(left.filter { $0.durable == true }.count, PaywalloConstants.pendingRetryMaxDurableItems)
        XCTAssertEqual(left.filter { $0.durable != true }.count, PaywalloConstants.pendingRetryMaxItems)
    }

    func testReserve_thatDidNotReachTheDisk_isReportedAsFailure() async {
        let broken = ReadOnlyStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        let queue = PendingRetry(storage: broken, storageKey: "broken")

        let id = await queue.reserve(url: "/e", body: Data(), headers: [:], durable: true)

        XCTAssertNil(id)
    }

    func testDisposedBatcher_doesNotFinishNorMarkTheSale() async {
        let batcher = EventBatcher()
        batcher.initialize(post: { _, _, _, _ in }, contextProvider: { IngestContext() })
        batcher.dispose()

        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "BRL")
        await makeService(batcher: batcher).settle(sale, paywallId: nil, variantId: nil) { self.finished += 1 }

        XCTAssertEqual(finished, 0)
        XCTAssertFalse(ledger.wasEmitted("t1"))
    }

    // MARK: - Pending purchase

    func testCancelledSecondTap_keepsThePendingPurchase() {
        ledger.recordIntent("p", distinctId: "buyer")
        _ = service.failed(
            PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase), productId: "p", paywallId: nil
        )
        ledger.recordIntent("p", distinctId: "other")
        _ = service.failed(
            PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled), productId: "p", paywallId: nil
        )

        XCTAssertEqual(PurchaseLedger(storage: storage).intent(productId: "p", purchaseDate: Date())?.distinctId, "buyer")
    }

    // MARK: - Transaction.updates

    private func update(
        _ id: String, type: TransactionUpdateType = .renewed, isPurchase: Bool = false
    ) -> IncomingTransaction {
        IncomingTransaction(
            productId: "p",
            transactionId: id,
            type: type,
            purchaseDate: Date(),
            isPurchase: isPurchase,
            facts: {
                var sale = SaleFacts(productId: "p", transactionId: id, price: 9.9, currency: "BRL")
                sale.priceFromStore = true
                return sale
            },
            finish: { self.finished += 1 }
        )
    }

    func testPurchaseWithoutIntent_isASaleAndARenewalCarriesAmountAndCurrency() async {
        await service.process(update("t1", isPurchase: true))
        await service.process(update("t2"))

        XCTAssertEqual(spy.values("type"), ["completed", "renewed"])
        XCTAssertEqual(spy.sent[1].properties["amount"]?.value as? Double, 9.9)
        XCTAssertEqual(spy.values("currency"), ["BRL", "BRL"])
        XCTAssertEqual(finished, 0, "only what the SDK started is finished")
    }

    func testApprovedPurchase_isAttributedToWhoStartedIt() async {
        ledger.recordIntent("p", distinctId: "buyer", paywallId: "pw", variantId: "v")
        ledger.markPending("p")
        var approved: [String] = []
        let stop = service.onPurchaseApproved { productId, _ in approved.append(productId) }
        defer { stop() }

        await service.process(update("t1", isPurchase: true))

        XCTAssertEqual(spy.sent.first?.distinctId, "buyer")
        XCTAssertEqual(spy.values("paywall_id"), ["pw"])
        XCTAssertEqual(approved, ["p"])
        XCTAssertEqual(finished, 1)
    }

    func testIntentIsReadBeforeRevocation() async {
        ledger.recordIntent("p")

        await service.process(update("t1", type: .canceled, isPurchase: true))

        XCTAssertEqual(spy.values("type"), ["completed", "canceled"])
        XCTAssertEqual(finished, 1)
    }

    func testRedeliveryAfterMarkEmitted_isStillFinished() async {
        ledger.markOwned("t1")
        ledger.markEmitted("t1")

        await service.process(update("t1"))

        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished, 1)
    }

    func testRenewalThatCouldNotBeRecorded_staysOpen() async {
        spy.accepts = false

        await service.process(update("t1"))

        XCTAssertEqual(finished, 0)
    }

    func testMigratedSale_keepsTheBuyerOfTheOldQueue() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "product_id": "p", "transaction_id": "1", "price_local": 9.99, "currency": "BRL",
            "distinct_id": "old-buyer",
        ])
        await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
        store(FakeTransaction(id: 1, originalID: 1))

        await service.migrateLegacyValidations()

        XCTAssertEqual(spy.sent.first?.distinctId, "old-buyer")
        XCTAssertEqual(spy.sent.first?.properties["price_source"]?.value as? String, "store")
    }

    // MARK: - Only what the SDK started is finished

    func testForeignTransaction_isEmittedOnceAndLeftOpen() async {
        await service.process(update("t1"))
        await service.process(update("t1"))
        await service.process(update("t1", type: .refunded))
        await service.process(update("t1", type: .refunded))

        XCTAssertEqual(spy.values("type"), ["renewed", "refunded"])
        XCTAssertEqual(finished, 0)
    }

    func testDirectPurchase_goesToTheBuyerAndIsFinished() async {
        ledger.recordIntent("p", distinctId: "buyer")
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "BRL")

        await service.settleDirect(sale, distinctId: "buyer", paywallId: "pw", variantId: nil) { self.finished += 1 }
        await service.process(update("t1"))

        XCTAssertEqual(spy.sent.map(\.distinctId), ["buyer"])
        XCTAssertEqual(finished, 2, "the redelivery of ours is finished too")
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    // MARK: - Family, organization and group access

    func testSharedAccess_isNeitherASaleNorFinished() async {
        ledger.recordIntent("p", distinctId: "buyer")
        var shared = update("t1", isPurchase: true)
        shared.isOwnPurchase = false

        await service.process(shared)
        await service.settleRestored(shared)

        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished, 0)
        XCTAssertNotNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    // MARK: - Restore

    func testRestoredOpenPurchase_goesToWhoStartedIt() async {
        ledger.recordIntent("p", distinctId: "buyer")

        await service.settleRestored(update("t1", isPurchase: true))

        XCTAssertEqual(spy.sent.map(\.distinctId), ["buyer"])
        XCTAssertEqual(finished, 1)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    func testRestore_leavesWhatItDidNotStart() async {
        await service.settleRestored(update("t1"))
        ledger.markOwned("t2")
        await service.settleRestored(update("t2"))
        ledger.markEmitted("t3")
        await service.settleRestored(update("t3"))

        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished, 0)

        ledger.markOwned("t3")
        await service.settleRestored(update("t3"))
        XCTAssertEqual(finished, 1)
    }

    // MARK: - Incomplete sales

    func testSaleWithoutAmountOrCurrency_waitsForAnotherAttempt() async {
        let incomplete = [
            SaleFacts(productId: "p", transactionId: "t1", currency: "BRL"),
            SaleFacts(productId: "p", transactionId: "t1", price: 9.9),
            SaleFacts(productId: "p", transactionId: "t1", price: 0, isFreeTrial: true),
        ]
        for sale in incomplete {
            let recorded = await service.settle(sale, paywallId: nil, variantId: nil) { self.finished += 1 }
            XCTAssertFalse(recorded)
        }
        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished, 0)
        XCTAssertFalse(ledger.wasEmitted("t1"))

        let complete = SaleFacts(productId: "p", transactionId: "t1", price: 9.9, currency: "BRL")
        await service.settle(complete, paywallId: nil, variantId: nil) { self.finished += 1 }
        XCTAssertEqual(spy.values("type"), ["completed"])
        XCTAssertEqual(finished, 1)
    }

    func testCancellationAndRefund_goOutWithoutAmount() async {
        for kind in ["canceled", "refunded"] {
            var facts = SaleFacts(productId: "p", transactionId: "t1")
            facts.kind = kind
            await service.settle(facts, paywallId: nil, variantId: nil) {}
        }

        XCTAssertEqual(spy.values("type"), ["canceled", "refunded"])
    }

    func testEverySaleAndRefundInvalidatesTheStatus_onlyASaleIsFlagged() async {
        var settled: [Bool] = []
        service.onSaleSettled = { settled.append($0) }

        await service.process(update("t1"))
        await service.process(update("t1", type: .refunded))

        XCTAssertEqual(settled, [true, false])
    }

    // MARK: - Ledger

    func testAPurchaseAlreadyRecorded_isForgottenOnRedelivery() async {
        ledger.recordIntent("p")
        ledger.markEmitted("t1")

        await service.process(update("t1", isPurchase: true))

        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    func testSecondPendingPurchase_keepsTheFirstRequest() {
        for buyer in ["first", "second"] {
            ledger.recordIntent("p", distinctId: buyer)
            ledger.markPending("p")
        }

        XCTAssertEqual(ledger.intent(productId: "p", purchaseDate: Date())?.distinctId, "first")
    }

    func testCatalogCurrency_isNotAStorePrice() {
        let charged = SaleFacts.charge(
            transactionPrice: 9.9, transactionCurrency: nil, isFreeTrial: false, isIntroductory: false,
            introductoryPrice: nil, regularPrice: 9.9, catalogCurrency: "BRL"
        )

        XCTAssertFalse(charged.fromStore)
        XCTAssertEqual(charged.currency, "BRL")
    }

    private func store(_ transaction: FakeTransaction) {
        service.productLookup = { _ in [] }
        service.storeTransaction = { id in String(transaction.id) == id ? transaction : nil }
    }

    private func queueLegacy() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "product_id": "p", "transaction_id": "1", "price_local": 9.9, "currency": "BRL", "paywall_placement": "pw",
        ])
        await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
    }

    func testMigratedSaleWithoutTheCurrencyOfTheStore_waits() async throws {
        try await queueLegacy()
        store(FakeTransaction(id: 1, originalID: 1, currencyIdentifier: nil))

        await service.migrateLegacyValidations()

        XCTAssertTrue(spy.sent.isEmpty, "the stored currency does not count")
        let left = await queue.size()
        XCTAssertEqual(left, 1)
        XCTAssertTrue(ledger.isOwned("1"))
    }

    func testMigratedFamilyAccess_isDroppedWithoutASale() async throws {
        try await queueLegacy()
        store(FakeTransaction(id: 1, originalID: 1, ownershipType: .familyShared))

        await service.migrateLegacyValidations()

        XCTAssertTrue(spy.sent.isEmpty)
        let left = await queue.size()
        XCTAssertEqual(left, 0)
    }

    // MARK: - Durable queue

    func testIdleTransactionEvents_surviveTheOverflowOfOtherRequests() async {
        let sale = await queue.reserve(url: "/sale", body: Data(), headers: [:], durable: true)
        await queue.markFailed(sale!)

        for _ in 0...PaywalloConstants.pendingRetryMaxItems {
            await queue.save(url: "/other", body: Data(), headers: [:])
        }

        let left = await queue.snapshot()
        XCTAssertEqual(left.filter { $0.url == "/sale" }.count, 1)
    }

    private func seed(_ queue: PendingRetry) async {
        await queue.save(url: "/other", body: Data(), headers: [:])
        await queue.save(url: LegacyValidationMigration.path, body: Data(), headers: [:])
        _ = await queue.reserve(url: "/sale", body: Data(), headers: [:], durable: true)
    }

    func testClearingTheOfflineQueue_keepsTheSales() async {
        await seed(.shared)

        await PaywalloClient.shared.clearOfflineQueue()

        let left = await PendingRetry.shared.snapshot().map(\.url)
        await PendingRetry.shared.clear()
        XCTAssertEqual(left.sorted(), ["/sale", LegacyValidationMigration.path])
    }

    func testErasingUserData_dropsTheSalesToo() async throws {
        let suite = "erase-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let identity = IdentityManager(secureStorage: SecureStorage(
            nativeStorage: NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        ))
        try await identity.initialize()
        let url = "/erase-\(UUID().uuidString)"
        await PendingRetry.shared.save(url: url, body: Data(), headers: [:])

        await identity.deleteUserData()

        let left = await PendingRetry.shared.snapshot().filter { $0.url == url }
        XCTAssertTrue(left.isEmpty)
    }

    // MARK: - price_source

    private func emit(
        transactionPrice: Double?,
        isFreeTrial: Bool = false,
        isIntroductory: Bool = false
    ) async -> [String: AnyCodable] {
        let charged = SaleFacts.charge(
            transactionPrice: transactionPrice, transactionCurrency: "BRL",
            isFreeTrial: isFreeTrial, isIntroductory: isIntroductory,
            introductoryPrice: 1.9, regularPrice: 39.9, catalogCurrency: "USD"
        )
        var sale = SaleFacts(
            productId: "p", transactionId: UUID().uuidString, price: charged.price,
            currency: charged.currency, isFreeTrial: isFreeTrial
        )
        sale.priceFromStore = charged.fromStore
        await service.settle(sale, paywallId: nil, variantId: nil) {}
        return spy.sent.last?.properties ?? [:]
    }

    private func assert(_ props: [String: AnyCodable], amount: Double, source: String?, line: UInt = #line) {
        XCTAssertEqual(props["amount"]?.value as? Double, amount, line: line)
        XCTAssertEqual(props["price_source"]?.value as? String, source, line: line)
    }

    func testPriceSource_onlyForWhatTheStoreTransactionReported() async {
        let normal = await emit(transactionPrice: 39.9)
        assert(normal, amount: 39.9, source: "store")
        let paidIntro = await emit(transactionPrice: 1.9, isIntroductory: true)
        assert(paidIntro, amount: 1.9, source: "store")
        let promotional = await emit(transactionPrice: 19.9)
        assert(promotional, amount: 19.9, source: "store")
        let trial = await emit(transactionPrice: nil, isFreeTrial: true)
        assert(trial, amount: 0, source: "store")
        let fromProduct = await emit(transactionPrice: nil)
        assert(fromProduct, amount: 39.9, source: nil)
    }

    func testZeroAmount_isSentNotOmitted() async {
        let free = await emit(transactionPrice: 0)
        assert(free, amount: 0, source: "store")
    }

    // MARK: - Public service

    func testPublicService_sharesTheLedgerAndHasAnEmitter() {
        let api = ApiClient(serverUrl: "https://api.test.com", appKey: "pk_test_key")
        let first = IAPService(apiClient: api)
        let second = IAPService(apiClient: api)

        XCTAssertTrue(first.ledger === second.ledger)
        XCTAssertNotNil(first.transactionEmitter)
    }

    func testEventIdDerivesFromTheTransaction() async {
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "BRL")
        await service.settle(sale, paywallId: nil, variantId: nil) {}
        ledger = PurchaseLedger(storage: ReadOnlyStorage(service: "x\(suite)"))
        await makeService(batcher: spy).settle(
            SaleFacts(productId: "p", transactionId: "t1", price: 1, currency: "BRL"), paywallId: nil, variantId: nil
        ) {}

        XCTAssertEqual(Set(spy.sent.map(\.eventId)), [deterministicUUID("transaction:completed:t1")])
    }
}

/// The catalog may be read while it is being loaded (run with `--sanitize=thread`).
final class IAPServiceConcurrencyTests: XCTestCase {
    private final class CatalogStub: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let body = Data(#"{"data":[{"storeProductId":"p","name":"P","price":1}]}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    func testProductsCache_loadAndReadConcurrently() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogStub.self]
        let http = HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: configuration)
        )
        let service = IAPService(apiClient: ApiClient(httpClient: http, appKey: "pk"))

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { _ = await service.loadProducts(productIds: ["p"]) } }
            group.addTask { for _ in 0..<100_000 { _ = service.getProduct("p") } }
        }
    }
}
