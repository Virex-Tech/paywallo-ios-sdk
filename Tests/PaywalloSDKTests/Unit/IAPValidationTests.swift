import StoreKit
import XCTest
@testable import PaywalloSDK

// MARK: - Spy

private final class IAPSpyBatcher: EventBatcherProtocol {
    var calls: [(name: String, properties: [String: AnyCodable], priority: EventPriority)] = []
    /// Shared ordering log so a test can assert finish-after-emit.
    var timeline: [String] = []

    func enqueue(name: String, properties: [String: AnyCodable], priority: EventPriority, timestamp: TimeInterval?) {
        calls.append((name: name, properties: properties, priority: priority))
        timeline.append("emit:\(name)")
    }

    func flush() async {}
    func dispose() {}
}

/// The only lines that know how a version settles a sale: on 2.11.2 the same tests run with the body
/// of this function calling `validateAndSettle`.
private extension IAPService {
    func sell(_ id: String, _ product: String, _ amount: Double, _ currency: String, trial: Bool = false, buyer: String? = nil, finish: @escaping () async -> Void) async {
        await settle(
            purchase: Purchase(productId: product, transactionId: id, transactionDate: 0, receipt: "jws", platform: .ios),
            price: StorePrice(amount: Decimal(string: "\(amount)"), currency: currency, isFreeTrial: trial),
            buyer: buyer, paywallId: "pw_1", variantId: "var_1", finish: finish
        )
    }
}

// MARK: - Tests

/// A purchase made through `IAPService`, whose old route `POST /sdk/purchases/validate` the server no
/// longer has. The sale has to arrive as React Native sends it: `transaction {completed}`.
final class IAPValidationTests: XCTestCase {

    private var apiClient: ApiClient!
    private var batcher: EventBatcher!
    private var service: IAPService!
    private var distinctId: String?
    private var realSleep: ((Int) async -> Void)!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        await PendingRetry.shared.clear()
        realSleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let httpClient = HttpClient(
            baseUrl: "https://api.test.com",
            timeout: 10,
            retryConfig: RetryConfig(maxRetries: 2, baseDelay: 0.0, maxDelay: 0.0),
            debug: false,
            globalHeaders: [:],
            session: URLSession(configuration: config)
        )
        let api = ApiClient(httpClient: httpClient, appKey: "pk_test_key", debug: false)
        apiClient = api

        batcher = EventBatcher()
        start()
        distinctId = "distinct_1"
        service = makeService(batcher)
    }

    override func tearDown() async throws {
        RetryTiming.sleep = realSleep
        MockURLProtocol.reset()
        await PendingRetry.shared.clear()
        try await super.tearDown()
    }

    private func start() {
        batcher.initialize(
            post: { [apiClient] in await apiClient!.postWithQueue(url: $0, payload: $1, label: $2, priority: $3) },
            contextProvider: { IngestContext() },
            distinctIdProvider: { "distinct_1" }
        )
    }

    /// No product is ever loaded: the price has to come from the purchase itself.
    private func makeService(_ batcher: EventBatcherProtocol) -> IAPService {
        let service = IAPService(apiClient: apiClient, debug: false)
        service.setTransactionEmitter(TransactionEmitter(
            batcher: batcher,
            productProvider: { _ in nil },
            distinctIdProvider: { [weak self] in self?.distinctId }
        ))
        return service
    }

    /// The server of today: the old route answers 404 and the events get `status`.
    private func serve(_ status: Int) {
        for _ in 0..<12 {
            MockURLProtocol.enqueue { request in
                let gone = request.url!.path.hasSuffix("/purchases/validate")
                return (HTTPURLResponse(url: request.url!, statusCode: gone ? 404 : status, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
        }
    }

    private func sales(in bodies: [Data]) -> [String] {
        bodies.flatMap { body -> [String] in
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return (json?["events"] as? [[String: Any]] ?? []).map { event in
                let sale = event["payload"] as? [String: Any] ?? [:]
                return ["type", "tx_id", "product_id", "amount", "currency", "paywall_id", "variant_id"].map { "\(sale[$0] ?? "-")" }.joined(separator: " ")
            }
        }
    }

    private func requests(to path: String) -> Int {
        MockURLProtocol.capturedRequests.filter { $0.url?.path.hasSuffix(path) == true }.count
    }

    // MARK: - The route that no longer exists

    func testSale_arrivesOnceWithItsPrice_andNothingIsAskedOfTheOldRoute() async {
        serve(200)
        var finished = 0

        await service.sell("txn_001", "com.test.pro", 59.99, "USD") { finished += 1 }

        XCTAssertEqual(requests(to: "/sdk/purchases/validate"), 0, "this route left the server and answers 404")
        XCTAssertEqual(sales(in: MockURLProtocol.capturedRequests.compactMap(bodyData)), ["completed txn_001 com.test.pro 59.99 USD pw_1 var_1"])
        XCTAssertEqual(finished, 1)
        let pending = await PendingRetry.shared.snapshot()
        XCTAssertTrue(pending.isEmpty)
    }

    /// Killed right after StoreKit closes the transaction, the app still has the sale to send.
    func testSale_withTheServerDown_isOnDiskBeforeItIsFinished() async {
        serve(503)
        var onDisk: [String] = []

        await service.sell("txn_001", "com.test.pro", 4.5, "EUR") { [self] in
            onDisk = sales(in: await PendingRetry.shared.snapshot().map(\.body))
        }

        XCTAssertEqual(onDisk, ["completed txn_001 com.test.pro 4.5 EUR pw_1 var_1"])
        XCTAssertEqual(requests(to: "/sdk/purchases/validate"), 0)
    }

    /// `fullReset()` with the store sheet open: the sale waits and leaves with the next `initialize()`.
    /// It is only in memory, so the transaction stays open: killed before that, StoreKit still has it.
    func testSale_duringAFullReset_leavesWithTheNextStart() async throws {
        serve(200)
        batcher.dispose()
        await service.sell("txn_001", "com.test.pro", 19.9, "BRL") { XCTFail("finished with the sale only in memory") }
        XCTAssertEqual(MockURLProtocol.capturedRequests.count, 0)

        start()
        for _ in 0..<500 where requests(to: "/sdk/ingest/batch") == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(sales(in: MockURLProtocol.capturedRequests.compactMap(bodyData)), ["completed txn_001 com.test.pro 19.9 BRL pw_1 var_1"])
    }

    /// A bought, and B was the user before the sheet closed.
    func testSale_leavesUnderTheNameOfWhoOpenedTheSheet() async {
        serve(200)
        await service.sell("txn_001", "com.test.pro", 19.9, "BRL", buyer: "A") {}
        await service.sell("txn_002", "com.test.pro", 19.9, "BRL") {}
        let people = MockURLProtocol.capturedRequests.compactMap(bodyData).map { body -> String in
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return (json?["context"] as? [String: Any])?["distinct_id"] as? String ?? "-"
        }
        XCTAssertEqual(people, ["A", "distinct_1"])
    }

    /// Nothing was charged yet: the full price would count as revenue.
    func testFreeTrial_isNotASaleAtFullPrice() async {
        serve(200)
        await service.sell("txn_001", "com.test.pro", 0, "USD", trial: true) {}
        XCTAssertEqual(sales(in: MockURLProtocol.capturedRequests.compactMap(bodyData)), ["trial_started txn_001 com.test.pro 0 USD pw_1 var_1"])
    }

    /// The app put its own `EventBatcherProtocol` in between, and its `enqueue` returns before the POST.
    func testSale_throughABatcherOfTheApp_isOnDiskBeforeItIsFinished() async {
        final class Bridge: EventBatcherProtocol {
            let batcher: EventBatcher
            init(_ batcher: EventBatcher) { self.batcher = batcher }
            func enqueue(name: String, properties: [String: AnyCodable], priority: EventPriority, timestamp: TimeInterval?) {
                batcher.enqueue(name: name, properties: properties, priority: priority, timestamp: timestamp)
            }
            func flush() async {}
            func dispose() {}
        }
        serve(503)
        var onDisk: [String] = []
        await makeService(Bridge(batcher)).sell("txn_001", "com.test.pro", 19.9, "BRL") { [self] in
            onDisk = sales(in: await PendingRetry.shared.snapshot().map(\.body))
        }
        XCTAssertEqual(onDisk, ["completed txn_001 com.test.pro 19.9 BRL pw_1 var_1"])
    }

    /// StoreKit hands over again what was not finished: the same event, which the server already has. It
    /// does not even leave while the first one waits on the disk.
    func testTheSamePurchaseHandedOverAgain_isTheSameEvent() async throws {
        let emitter = TransactionEmitter(batcher: batcher, productProvider: { _ in nil }, distinctIdProvider: { "B" })
        serve(503)
        await service.sell("2000000000000001", "com.test.pro", 19.9, "BRL") {}
        let attempts = MockURLProtocol.capturedRequests.count
        emitter.emitTransactionUpdate(type: "renewed", productId: "com.test.pro", transactionId: "2000000000000001", amount: 19.9, currency: "BRL")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(MockURLProtocol.capturedRequests.count, attempts)
        let waiting = await PendingRetry.shared.snapshot()
        XCTAssertEqual(waiting.count, 1)

        await PendingRetry.shared.clear()
        MockURLProtocol.reset()
        serve(200)
        emitter.emitTransactionUpdate(type: "renewed", productId: "com.test.pro", transactionId: "2000000000000001", amount: 19.9, currency: "BRL")
        emitter.emitTransactionUpdate(type: "renewed", productId: "com.test.pro", transactionId: "2000000000000002", amount: 19.9, currency: "BRL")
        for _ in 0..<500 where requests(to: "/sdk/ingest/batch") < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        let again = MockURLProtocol.capturedRequests.compactMap(bodyData).compactMap { SaleEvent(url: EventBatcher.v2BatchEndpoint, body: $0) }
        XCTAssertEqual(again.first { $0.transactionId == "2000000000000001" }?.id, waiting.first?.sale?.id)
        XCTAssertEqual(Set(again.map(\.id)).count, 2)
        XCTAssertTrue(again.allSatisfy { UUID(uuidString: $0.id) != nil })
    }

    /// What `Transaction.updates` brings is closed by the same rule as a purchase.
    func testARenewalIsFinishedOnceTheSaleIsSafe() async {
        func renewal(_ id: String, _ type: TransactionUpdateType = .renewed, _ finish: (() async -> Void)?) -> TransactionUpdate {
            TransactionUpdate(
                transactionId: id, productId: "com.test.pro", updateType: type, transactionDate: Date(),
                price: StorePrice(amount: 19.9, currency: "BRL"), finish: finish
            )
        }
        func bring(_ update: TransactionUpdate) async {
            if let ticket = service.report(update) { await service.close(update, ticket) }
        }
        var finished: [String] = []
        serve(503)
        await bring(renewal("2000000000000001") { finished.append("on disk") })
        MockURLProtocol.reset()
        serve(200)
        await bring(renewal("2000000000000002") { finished.append("accepted") })
        // The app still has to deliver a consumable.
        await bring(renewal("2000000000000003", .renewed, nil))
        await bring(renewal("2000000000000004", .refunded) { finished.append("refunded") })
        for _ in 0..<500 where requests(to: "/sdk/ingest/batch") < 3 { try? await Task.sleep(nanoseconds: 2_000_000) }
        batcher.dispose()
        await bring(renewal("2000000000000005") { finished.append("in memory") })
        distinctId = nil
        await bring(renewal("2000000000000006") { finished.append("nobody") })
        XCTAssertEqual(finished, ["on disk", "accepted"])
    }

    // MARK: - Order and what is not a sale

    func testSettle_emitsBeforeItFinishes() async {
        let spy = IAPSpyBatcher()
        await makeService(spy).sell("txn_001", "com.test.pro", 19.9, "BRL") { spy.timeline.append("finish") }
        XCTAssertEqual(spy.timeline, ["emit:transaction", "finish"])
        XCTAssertEqual(spy.calls.first?.priority, .critical)
    }

    func testSettle_withoutADistinctId_leavesTheTransactionOpen() async {
        distinctId = ""
        await service.sell("txn_001", "com.test.pro", 19.9, "BRL") { XCTFail("StoreKit has to deliver it again") }
        XCTAssertTrue(MockURLProtocol.capturedRequests.isEmpty)
    }

    /// The app never asked for tracking: open, a consumable could not be bought twice.
    func testSettle_withoutAnEmitter_finishes() async {
        var finished = 0
        await IAPService(apiClient: apiClient).sell("txn_001", "com.test.pro", 19.9, "BRL") { finished += 1 }
        XCTAssertEqual(finished, 1)
    }

    func testUnverifiedTransaction_isAPurchaseErrorAndNotASale() throws {
        XCTAssertEqual(try StoreKitManager.verified(.verified("signed")), "signed")
        XCTAssertThrowsError(try StoreKitManager.verified(VerificationResult.unverified("signed", .invalidSignature))) { error in
            XCTAssertEqual((error as? PurchaseError)?.code, PurchaseErrorCode.validationFailed)
            XCTAssertEqual((error as? PurchaseError)?.userCancelled, false)
        }
    }

    // MARK: - deleteUserData()

    /// Erased between two attempts: the sale neither leaves nor stays, and closed it is not redelivered
    /// under the name of the next person.
    func testSettle_erasedInTheMiddle_sendsAndKeepsNothing() async {
        MockURLProtocol.enqueue { _ in
            UserDataErasure.begin()
            throw URLError(.networkConnectionLost)
        }
        var finished = 0

        await service.sell("txn_001", "com.test.pro", 19.9, "BRL") { finished += 1 }

        let pending = await PendingRetry.shared.snapshot()
        XCTAssertEqual(MockURLProtocol.capturedRequests.count, 1)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(finished, 1)
    }

    func testEnrichInstall_erasedDuringTheLastAttempt_isNotPersisted() async {
        for _ in 0..<2 { MockURLProtocol.enqueueError(URLError(.networkConnectionLost)) }
        MockURLProtocol.enqueue { _ in
            UserDataErasure.begin()
            throw URLError(.networkConnectionLost)
        }

        await apiClient.enrichInstall(distinctId: "erased", idfa: "idfa", attStatus: "authorized")

        let pending = await PendingRetry.shared.snapshot()
        XCTAssertEqual(MockURLProtocol.capturedRequests.count, 3)
        XCTAssertTrue(pending.isEmpty)
    }

    /// What carries no data of the person goes on: a GET for the products keeps its attempts.
    func testHttpClient_eraseDoesNotStopTheRetryOfAGet() async throws {
        MockURLProtocol.enqueue { _ in
            UserDataErasure.begin()
            throw URLError(.networkConnectionLost)
        }
        let response = try await apiClient.httpClient.getRaw(path: "/sdk/plans")
        XCTAssertTrue(response.ok)
        XCTAssertEqual(MockURLProtocol.capturedRequests.count, 2)
    }
}
