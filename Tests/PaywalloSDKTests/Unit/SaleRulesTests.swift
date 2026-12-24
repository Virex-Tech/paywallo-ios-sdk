import StoreKit
import XCTest
@testable import PaywalloSDK

private final class RecordingBatcher: EventBatcherProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(properties: [String: AnyCodable], distinctId: String)] = []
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
        record(properties, distinctId)
    }

    private func record(_ properties: [String: AnyCodable], _ distinctId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if accepts { events.append((properties, distinctId)) }
        return accepts
    }

    /// "tx:type:buyer", sorted: deliveries in parallel have no order.
    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events.map {
            "\($0.properties["tx_id"]?.value ?? "?"):\($0.properties["type"]?.value ?? "?"):\($0.distinctId)"
        }.sorted()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private struct FakeTransaction: VerifiedTransaction {
    var id: UInt64 = 2
    var originalID: UInt64 = 2
    var productID = "p"
    var purchaseDate = Date()
    var appAccountToken: UUID?
    var price: Decimal? = 9.9
    var ownershipType = StoreKit.Transaction.OwnershipType.purchased
    var isPurchaseReason = false
    var appliedOfferType: StoreKit.Transaction.OfferType?
    var offerPaymentMode: String?
    var currencyIdentifier: String? = "BRL"
    func finish() async {}
}

/// Who a store transaction belongs to, and what it is.
final class SaleRulesTests: XCTestCase {
    private var storage: NativeStorage!
    private var queue: PendingRetry!
    private var ledger: PurchaseLedger!
    private var spy: RecordingBatcher!
    private var service: IAPService!
    private var suite = ""
    private let finished = Counter()
    private let lookups = Counter()

    override func setUp() async throws {
        try await super.setUp()
        suite = "rules-\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        queue = PendingRetry(storage: storage, storageKey: "pending")
        ledger = PurchaseLedger(storage: storage)
        spy = RecordingBatcher()
        service = makeService()
        await service.legacyMigration?.value
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeService(queue: PendingRetry? = nil) -> IAPService {
        let api = ApiClient(serverUrl: "https://api.test.com", appKey: "pk_test_key")
        let service = IAPService(apiClient: api, debug: false, ledger: ledger, retryQueue: queue ?? self.queue)
        service.setTransactionEmitter(
            TransactionEmitter(batcher: spy, productProvider: { _ in nil }, distinctIdProvider: { "current" })
        )
        return service
    }

    private func delivery(
        _ id: String,
        _ type: TransactionUpdateType = .renewed,
        isPurchase: Bool = true,
        daysAgo: Double = 0,
        token: UUID? = nil
    ) -> IncomingTransaction {
        let finished = finished
        let lookups = lookups
        return IncomingTransaction(
            productId: "p",
            transactionId: id,
            type: type,
            purchaseDate: Date().addingTimeInterval(-daysAgo * 86_400),
            isPurchase: isPurchase,
            facts: {
                lookups.add()
                try? await Task.sleep(nanoseconds: 20_000_000)
                return SaleFacts(productId: "p", transactionId: id, price: 9.9, currency: "BRL")
            },
            finish: { finished.add() },
            appAccountToken: token
        )
    }

    private func open(daysAgo: Double, pending: Bool = false, buyer: String = "buyer") {
        ledger.recordIntent("p", distinctId: buyer, at: Date().addingTimeInterval(-daysAgo * 86_400))
        if pending { ledger.markPending("p") }
    }

    // MARK: - A renewal does not take the purchase

    private let expected = ["orig:canceled:current", "orig:completed:buyer", "renew:renewed:current"]

    func testOriginalAndRenewalInParallel() async {
        open(daysAgo: 8.1, pending: true)

        async let original: Void = service.process(delivery("orig", .canceled, daysAgo: 8))
        async let renewal: Void = service.process(delivery("renew", isPurchase: false, daysAgo: 1))
        _ = await (original, renewal)

        XCTAssertEqual(spy.sent, expected)
    }

    func testRenewalFirst() async {
        open(daysAgo: 8.1, pending: true)

        await service.process(delivery("renew", isPurchase: false, daysAgo: 1))
        await service.process(delivery("orig", .canceled, daysAgo: 8))

        XCTAssertEqual(spy.sent, expected)
    }

    func testOriginalFirst() async {
        open(daysAgo: 8.1, pending: true)

        await service.process(delivery("orig", .canceled, daysAgo: 8))
        await service.process(delivery("renew", isPurchase: false, daysAgo: 1))

        XCTAssertEqual(spy.sent, expected)
    }

    func testOnePurchaseAnswersOnlyOneTransaction() async {
        open(daysAgo: 0)

        async let first: Void = service.process(delivery("a"))
        async let second: Void = service.process(delivery("b"))
        _ = await (first, second)

        XCTAssertEqual(spy.sent.filter { $0.hasSuffix(":buyer") }.count, 1)
    }

    func testAPurchaseNotRecordedIsGivenBack() async {
        open(daysAgo: 0)
        spy.accepts = false
        await service.process(delivery("a"))
        spy.accepts = true

        await service.process(delivery("b"))

        XCTAssertEqual(spy.sent, ["b:completed:buyer"])
    }

    // MARK: - The store cancels and then charges

    func testCancelledThenCharged_isTheBuyersAndTellsThePaywall() async {
        open(daysAgo: 0)
        _ = service.failed(
            PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled), productId: "p", paywallId: nil
        )
        var approved: [String] = []
        let stop = service.onPurchaseApproved { approved.append($0) }
        defer { stop() }

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:buyer"])
        XCTAssertEqual(approved, ["p"])
        XCTAssertEqual(finished.value, 1)
    }

    func testACancelledAttemptIsForgottenAfterAnHour() async {
        open(daysAgo: 2.0 / 24)
        ledger.markFailed("p")

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:current"])
        XCTAssertEqual(finished.value, 0)
    }

    // MARK: - An orphan attempt

    func testAnUnansweredAttemptDoesNotClaimAChargeDaysLater() async {
        open(daysAgo: 20)

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:current"])
    }

    func testAChargeDatedAtTheTapIsOursHoweverLateItArrives() async {
        open(daysAgo: 8)

        await service.process(delivery("t1", daysAgo: 8))

        XCTAssertEqual(spy.sent, ["t1:completed:buyer"])
    }

    func testAnotherAccountTokenIsNotOurs() async {
        open(daysAgo: 0, buyer: "$paywallo_anon:\(UUID().uuidString)")

        await service.process(delivery("t1", token: UUID()))

        XCTAssertEqual(spy.sent, ["t1:completed:current"])
        XCTAssertEqual(finished.value, 0)
    }

    func testTheTokenOfTheBuyerStillMatchesAfterAReset() async {
        let token = UUID()
        open(daysAgo: 0, buyer: "$paywallo_anon:\(token.uuidString)")

        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["t1:completed:$paywallo_anon:\(token.uuidString)"])
    }

    // MARK: - Redelivery

    func testARecordedTransactionIsNotLookedUpAgain() async {
        await service.process(delivery("r", isPurchase: false))
        await service.process(delivery("c", .canceled, isPurchase: false))
        let before = lookups.value

        await service.process(delivery("r", isPurchase: false))
        await service.process(delivery("c", .canceled, isPurchase: false))

        XCTAssertEqual(lookups.value, before)
    }

    private final class SlowStorage: NativeStorage {
        override func get(_ key: String) -> String? {
            Thread.sleep(forTimeInterval: 0.3)
            return super.get(key)
        }
    }

    func testARedeliveryWaitsForTheSaleOfTheOldQueue() async throws {
        let slow = SlowStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        let body = try JSONSerialization.data(withJSONObject: [
            "product_id": "p", "transaction_id": "t1", "price_local": 9.9, "currency": "BRL",
            "distinct_id": "old-buyer",
        ])
        await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
        let service = makeService(queue: PendingRetry(storage: slow, storageKey: "pending"))

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:old-buyer"])
        XCTAssertEqual(finished.value, 1)
    }

    // MARK: - The old queue

    private func legacy(_ id: String, price: Double, _ signed: [String: Any]) async throws {
        var signed = signed
        signed["transactionId"] = id
        let payload = try JSONSerialization.data(withJSONObject: signed).base64EncodedString()
        // What the old `restore()` queued: no paywall.
        let body = try JSONSerialization.data(withJSONObject: [
            "product_id": "p", "transaction_id": id, "price_local": price, "currency": "USD",
            "receipt_data": "e30.\(payload).sig", "distinct_id": "restored",
        ])
        await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
    }

    func testAnOldRenewalGoesOutAsRenewed() async throws {
        try await legacy("7", price: 0, ["transactionReason": "RENEWAL", "price": 9900, "currency": "BRL"])
        try await legacy("8", price: 0, ["originalTransactionId": "1", "price": 9900, "currency": "BRL"])

        await service.migrateLegacyValidations()

        XCTAssertEqual(spy.sent, ["7:renewed:restored", "8:renewed:restored"])
        XCTAssertFalse(ledger.isOwned("7"))
        XCTAssertFalse(ledger.isOwned("8"))
    }

    func testARestoredPurchaseIsNotTakenAsOurs() async throws {
        try await legacy("7", price: 0, ["transactionReason": "PURCHASE", "price": 9900, "currency": "BRL"])

        await service.migrateLegacyValidations()

        XCTAssertEqual(spy.sent, ["7:completed:restored"])
        XCTAssertFalse(ledger.isOwned("7"))
    }

    func testAZeroThatIsNotATrialIsDropped() async throws {
        try await legacy("7", price: 0, [:])

        await service.migrateLegacyValidations()

        XCTAssertTrue(spy.sent.isEmpty)
        let left = await queue.size()
        XCTAssertEqual(left, 0)
    }

    // MARK: - What StoreKit says

    func testARenewalIsNotAPurchase() {
        let renewal = FakeTransaction(id: 3, originalID: 2)
        let resubscription = FakeTransaction(id: 3, originalID: 2, isPurchaseReason: true)

        XCTAssertFalse(service.incoming(renewal, type: .renewed).isPurchase)
        XCTAssertTrue(service.incoming(resubscription, type: .renewed).isPurchase)
        XCTAssertTrue(service.incoming(FakeTransaction(), type: .renewed).isPurchase)
    }

    func testFamilySharingIsNotAPurchase() async {
        var shared = FakeTransaction()
        shared.ownershipType = .familyShared

        await service.process(service.incoming(shared, type: .renewed))

        XCTAssertTrue(spy.sent.isEmpty)
    }

    func testAFreeTrialOfTheStoreTransactionIsRecognised() {
        var trial = FakeTransaction()
        trial.price = 0
        trial.appliedOfferType = .introductory
        if #available(iOS 17.2, macOS 14.2, *) {
            trial.offerPaymentMode = StoreKit.Transaction.Offer.PaymentMode.freeTrial.rawValue
        }

        XCTAssertTrue(SaleFacts(transaction: trial, storeProduct: nil, cached: nil).isFreeTrial)
        XCTAssertFalse(SaleFacts(transaction: FakeTransaction(), storeProduct: nil, cached: nil).isFreeTrial)
    }

    // MARK: - The purchase flow

    func testThePurchaseIsWrittenBeforeTheSheetOpens() async {
        let ledger = ledger!
        let seen = Counter()
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in
            if ledger.intent(productId: "p", purchaseDate: Date())?.distinctId == "buyer" { seen.add() }
            return (FakeTransaction(), "jws")
        }

        let result = await service.purchase(productId: "p", distinctId: "buyer", paywallId: nil, variantId: nil)

        XCTAssertTrue(result.success)
        XCTAssertEqual(seen.value, 1)
    }

    // MARK: - Where the sheet is anchored

    @MainActor
    func testThePaywallOfAnySceneAnchorsTheSheet() {
        func pick(_ scenes: [[String]]) -> String? {
            IAPAnchor.window(in: scenes)
        }
        XCTAssertEqual(pick([["app-a"], ["app-b", "paywall"]]), "paywall")
        XCTAssertEqual(pick([["other", "key"], ["app-b"]]), "key")
        XCTAssertEqual(pick([["first"], ["key"]]), "first")
        XCTAssertNil(pick([]))
    }
}

@MainActor
private enum IAPAnchor {
    static func window(in scenes: [[String]]) -> String? {
        guard #available(iOS 15.0, macOS 12.0, *) else { return nil }
        return StoreKitManager.anchorWindow(in: scenes, hasPaywall: { $0 == "paywall" }, isKey: { $0 == "key" })
    }
}
