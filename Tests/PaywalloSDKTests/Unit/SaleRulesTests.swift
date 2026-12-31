import StoreKit
import XCTest
@testable import PaywalloSDK

private final class RecordingBatcher: EventBatcherProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(properties: [String: AnyCodable], distinctId: String)] = []
    var accepts = true
    /// Runs while the event is being recorded.
    var onRecord: () async -> Void = {}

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
        await onRecord()
        return record(properties, distinctId)
    }

    private func record(_ properties: [String: AnyCodable], _ distinctId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if accepts { events.append((properties, distinctId)) }
        return accepts
    }

    var last: [String: AnyCodable]? {
        lock.lock()
        defer { lock.unlock() }
        return events.last?.properties
    }

    /// `tx_id` of the events marked `other_account`.
    var others: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events.filter { $0.properties["other_account"]?.value as? Bool == true }
            .compactMap { $0.properties["tx_id"]?.value as? String }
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

/// What the store still has open.
private final class OpenStore: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [FakeTransaction]
    private var ids: [UInt64] = []
    init(_ open: [FakeTransaction]) { self.open = open }
    var first: FakeTransaction? {
        lock.lock()
        defer { lock.unlock() }
        return open.first
    }
    var closed: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
    func close(_ id: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        open.removeAll { $0.id == id }
        ids.append(id)
    }
}

struct FakeTransaction: VerifiedTransaction {
    var id: UInt64 = 2
    var originalID: UInt64 = 2
    var productID = "p"
    var purchaseDate = Date()
    var signedDate = Date()
    var isConsumable = false
    var appAccountToken: UUID?
    var price: Decimal? = 9.9
    var ownershipType = StoreKit.Transaction.OwnershipType.purchased
    var isRenewalReason: Bool?
    var appliedOfferType: StoreKit.Transaction.OfferType?
    var offerPaymentMode: String?
    var currencyIdentifier: String? = "BRL"
    var revocationDate: Date?
    var expirationDate: Date?
    var isUpgraded = false
    var onFinish: @Sendable () async -> Void = {}
    func finish() async { await onFinish() }
}

private final class ReadOnlyStorage: NativeStorage, @unchecked Sendable {
    override func set(_ key: String, value: String) -> Bool { false }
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

    private func makeService(queue: PendingRetry? = nil, store: [FakeTransaction] = []) -> IAPService {
        let api = ApiClient(serverUrl: "https://api.test.com", appKey: "pk_test_key")
        let service = IAPService(apiClient: api, debug: false, ledger: ledger, retryQueue: queue ?? self.queue)
        // Before the emitter, which starts the migration of the old queue.
        service.productLookup = { _ in [] }
        service.storeTransaction = { id in store.first { String($0.id) == id } }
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

    // MARK: - Test mode

    func testADirectPurchaseOfATesterReachesNothingReal() async {
        let mode = TestMode(storage: MemoryStorage.make())
        mode.setUser("current")
        mode.answer(until: Date().addingTimeInterval(3600), userId: "current")
        let sheets = Counter()
        let reads = Counter()
        service.testMode = { mode }
        service.productLookup = { _ in [FakeTransaction()] }
        service.storeSheet = { _, _ in
            sheets.add()
            return nil
        }
        service.storeEntitlements = {
            reads.add()
            return []
        }

        let choices: [(choice: TestPurchaseChoice, error: String?)] = [
            (.cancel, PurchaseErrorCode.userCancelled), (.fail, PurchaseErrorCode.purchaseFailed), (.trial, nil),
        ]
        for expected in choices {
            service.askTestPurchase = { _ in expected.choice }
            let result = await service.purchase(productId: "p", distinctId: "buyer")
            XCTAssertEqual(result.success, expected.error == nil)
            XCTAssertEqual(result.error?.code, expected.error)
            XCTAssertEqual(result.purchase?.productId, expected.error == nil ? "p" : nil)
        }
        XCTAssertEqual(mode.purchases, [.init(productId: "p", isTrial: true)])
        let restored = await service.restore(distinctId: "buyer")
        XCTAssertEqual(restored.map(\.productId), ["p"])
        XCTAssertEqual(sheets.value, 0)
        XCTAssertEqual(reads.value, 0)
        XCTAssertNil(ledger.owed("p"))
        XCTAssertEqual(spy.sent, [])

        mode.clearPurchases()
        let nothing = await service.restore(distinctId: "buyer")
        XCTAssertTrue(nothing.isEmpty)
        XCTAssertEqual(reads.value, 0, "with nothing simulated it is empty, never the store")

        mode.setUser("someone else")
        _ = await service.restore(distinctId: "buyer")
        XCTAssertEqual(reads.value, 1, "outside the mode it goes to the store")
        _ = await service.purchase(productId: "p", distinctId: "buyer")
        XCTAssertEqual(sheets.value, 1, "outside the mode it goes to the store")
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

    // MARK: - A renewal that expired with the app closed

    /// Weekly renewal paid 10 days ago and delivered only now, already expired. An id is
    /// finished once per process: tests that count it do not share one.
    private func expiredRenewal(_ id: UInt64 = 7001) -> FakeTransaction {
        let finished = finished
        return FakeTransaction(
            id: id,
            purchaseDate: Date().addingTimeInterval(-10 * 86_400),
            isRenewalReason: true,
            expirationDate: Date().addingTimeInterval(-3 * 86_400),
            onFinish: { finished.add() }
        )
    }

    private func deliver(_ transaction: FakeTransaction) async {
        await service.process(service.incoming(transaction, type: transaction.updateType()))
    }

    func testARenewalThatExpiredWithTheAppClosedIsRecordedAndFinished() async {
        ledger.markSold(subscription: "2")

        await deliver(expiredRenewal(7101))
        await deliver(expiredRenewal(7102))
        await deliver(expiredRenewal(7101))

        XCTAssertEqual(spy.sent, ["7101:renewed:current", "7102:renewed:current"])
        XCTAssertEqual(spy.last?["amount"]?.value as? Double, 9.9)
        XCTAssertEqual(spy.last?["currency"]?.value as? String, "BRL")
        XCTAssertEqual(finished.value, 2)
    }

    func testAnExpiredRenewalIsNotFinishedBeforeItIsRecorded() async {
        ledger.markSold(subscription: "2")
        spy.accepts = false

        await deliver(expiredRenewal())
        XCTAssertEqual(finished.value, 0)

        spy.accepts = true
        await deliver(expiredRenewal())
        XCTAssertEqual(spy.sent, ["7001:renewed:current"])
        XCTAssertEqual(finished.value, 1)
    }

    func testAnExpiredRenewalOfASubscriptionSoldElsewhereStaysOpen() async {
        await deliver(expiredRenewal(7201))

        XCTAssertEqual(spy.sent, ["7201:renewed:current"])
        XCTAssertEqual(finished.value, 0)
    }

    /// A sale makes "inactive" answers untrusted for a while; one already over must not.
    func testAnExpiredRenewalDoesNotHoldBackTheEndOfTheSubscription() async {
        var settled: [Bool] = []
        service.onSaleSettled = { settled.append($0) }
        var current = expiredRenewal(7302)
        current.expirationDate = Date().addingTimeInterval(86_400)

        await deliver(expiredRenewal(7301))
        await deliver(current)

        XCTAssertEqual(settled, [false, true])
    }

    func testOnlyTheRenewalIsStillASaleAfterItExpired() {
        var transaction = expiredRenewal()
        transaction.isRenewalReason = nil
        XCTAssertEqual(transaction.updateType(), .renewed, "the store does not say, but it was paid")
        transaction.isRenewalReason = false
        XCTAssertEqual(transaction.updateType(), .canceled, "resubscription")
        transaction = expiredRenewal(2)
        XCTAssertEqual(transaction.updateType(), .canceled, "first purchase")
        transaction = expiredRenewal()
        transaction.isUpgraded = true
        XCTAssertEqual(transaction.updateType(), .canceled, "replaced by an upgrade")
        transaction.revocationDate = Date()
        XCTAssertEqual(transaction.updateType(), .refunded)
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
        let stop = service.onPurchaseApproved { productId, _ in approved.append(productId) }
        defer { stop() }

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:buyer"])
        XCTAssertEqual(approved, ["p"])
        XCTAssertEqual(finished.value, 1)
    }

    /// Cancelled on our paywall, bought through another SDK right after, which sends no token.
    func testAfterACancelAPurchaseWithoutOurTokenIsNotOurs() async {
        open(daysAgo: 0, buyer: UUID().uuidString)
        ledger.markFailed("p")
        var approved: [String] = []
        let stop = service.onPurchaseApproved { productId, _ in approved.append(productId) }
        defer { stop() }

        await service.settleRestored(delivery("t1"))
        XCTAssertEqual(spy.sent, [], "restoring emits only what is ours")
        await service.process(delivery("t1"))

        // Recorded as any transaction started elsewhere, and left open for who started it.
        XCTAssertEqual(spy.sent, ["t1:completed:current"])
        XCTAssertNil(spy.last?["paywall_id"])
        XCTAssertEqual(finished.value, 0)
        XCTAssertFalse(ledger.isOwned("t1"))
        XCTAssertTrue(approved.isEmpty)
    }

    func testCancelledThenChargedWithOurTokenIsOursOnce() async {
        let token = UUID()
        ledger.recordIntent("p", distinctId: token.uuidString, paywallId: "pw")
        ledger.markFailed("p")

        await service.process(delivery("t1", token: token))
        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["t1:completed:\(token.uuidString)"])
        XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "pw")
        XCTAssertTrue(ledger.isOwned("t1"))
    }

    /// An Ask to Buy approval has been reported to arrive without the token.
    func testAnApprovalWithoutATokenStillAnswersThePendingPurchase() async {
        let buyer = UUID().uuidString
        open(daysAgo: 1, pending: true, buyer: buyer)

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:\(buyer)"])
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

        let token = UUID()
        var approved: [String] = []
        let stop = service.onPurchaseApproved { productId, _ in approved.append(productId) }
        defer { stop() }

        await service.process(delivery("t1", token: token))
        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["t1:completed:current"])
        XCTAssertEqual(spy.others, ["t1"])
        XCTAssertNil(spy.last?["paywall_id"])
        XCTAssertEqual(finished.value, 0)
        XCTAssertTrue(approved.isEmpty)
        XCTAssertNotNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    func testTheTokenOfTheBuyerStillMatchesAfterAReset() async {
        let token = UUID()
        open(daysAgo: 0, buyer: "$paywallo_anon:\(token.uuidString)")

        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["t1:completed:$paywallo_anon:\(token.uuidString)"])
        XCTAssertNil(spy.last?["other_account"])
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
            "product_id": "p", "transaction_id": "1", "price_local": 9.9, "currency": "BRL",
            "distinct_id": "old-buyer",
        ])
        await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
        let service = makeService(
            queue: PendingRetry(storage: slow, storageKey: "pending"), store: [FakeTransaction(id: 1, originalID: 1)]
        )

        await service.process(delivery("1"))

        XCTAssertEqual(spy.sent, ["1:completed:old-buyer"])
        XCTAssertEqual(finished.value, 1)
    }

    // MARK: - The old queue

    private func migrate(_ transactions: [FakeTransaction], price: Double = 0) async throws {
        service = makeService(store: transactions)
        await service.legacyMigration?.value
        for transaction in transactions {
            // What the old `restore()` queued: no paywall.
            let body = try JSONSerialization.data(withJSONObject: [
                "product_id": "p", "transaction_id": String(transaction.id), "price_local": price, "currency": "USD",
                "distinct_id": "restored",
            ])
            await queue.save(url: LegacyValidationMigration.path, body: body, headers: [:])
        }
        await service.migrateLegacyValidations()
    }

    func testAnOldRenewalGoesOutAsRenewed() async throws {
        try await migrate(
            [FakeTransaction(id: 7, originalID: 1, isRenewalReason: true), FakeTransaction(id: 8, originalID: 1)], price: 9.9
        )

        XCTAssertEqual(spy.sent, ["7:renewed:restored", "8:renewed:restored"])
        XCTAssertFalse(ledger.isOwned("7"))
        XCTAssertFalse(ledger.isOwned("8"))
    }

    func testARestoredPurchaseIsNotTakenAsOurs() async throws {
        try await migrate([FakeTransaction(id: 7, originalID: 1, isRenewalReason: false)])

        XCTAssertEqual(spy.sent, ["7:completed:restored"])
        XCTAssertFalse(ledger.isOwned("7"))
    }

    func testAZeroThatIsNotATrialIsDropped() async throws {
        try await migrate([FakeTransaction(id: 7, originalID: 7, price: 0)], price: 9.9)

        XCTAssertTrue(spy.sent.isEmpty)
        let left = await queue.size()
        XCTAssertEqual(left, 0)
    }

    // MARK: - What StoreKit says

    func testARenewalIsNotAPurchase() {
        let renewal = FakeTransaction(id: 3, originalID: 2)
        let resubscription = FakeTransaction(id: 3, originalID: 2, isRenewalReason: false)

        XCTAssertFalse(service.incoming(renewal, type: .renewed).isPurchase)
        XCTAssertTrue(service.incoming(resubscription, type: .renewed).isPurchase)
        XCTAssertTrue(service.incoming(FakeTransaction(), type: .renewed).isPurchase)
        // The listener does not give the open purchase to what may be a renewal; the sheet
        // only takes for a renewal what the store calls one.
        XCTAssertFalse(renewal.isRenewal)
        XCTAssertFalse(resubscription.isRenewal)
        XCTAssertTrue(FakeTransaction(id: 3, originalID: 2, isRenewalReason: true).isRenewal)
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

    /// Buying what is already subscribed: the store answers with the current renewal.
    func testARenewalHandedBackByTheSheetIsNotASale() async {
        let id = newId()

        let result = await buy(FakeTransaction(id: id, originalID: 2, isRenewalReason: true))

        XCTAssertTrue(result.success)
        XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
        XCTAssertEqual(spy.sent, ["\(id):renewed:buyer"])
        XCTAssertNil(spy.last?["paywall_id"])
        XCTAssertNil(spy.last?["variant_id"])
        XCTAssertEqual(finished.value, 1)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    // MARK: - The renewal of a subscription the SDK sold is finished

    private func renewal(_ id: UInt64, of originalId: UInt64, reason: Bool? = true) -> FakeTransaction {
        let finished = finished
        return FakeTransaction(
            id: id, originalID: originalId, isRenewalReason: reason, onFinish: { finished.add() }
        )
    }

    private func receive(_ transaction: FakeTransaction, _ type: TransactionUpdateType = .renewed) async -> Int {
        let before = finished.value
        await service.process(service.incoming(transaction, type: type))
        return finished.value - before
    }

    func testTheRenewalOfASubscriptionSoldByTheSheetIsFinished() async {
        let (first, second) = (newId(), newId())
        _ = await buy(FakeTransaction(id: first, originalID: first))

        let count = await receive(renewal(second, of: first))

        XCTAssertEqual(count, 1)
        XCTAssertTrue(spy.sent.contains("\(second):renewed:current"))
        XCTAssertNil(spy.last?["paywall_id"])
    }

    func testTheRenewalIsFinishedAfterTheAppReopens() async {
        let (first, second) = (newId(), newId())
        _ = await buy(FakeTransaction(id: first, originalID: first))
        ledger = PurchaseLedger(storage: storage)
        service = makeService()

        let count = await receive(renewal(second, of: first))

        XCTAssertEqual(count, 1)
    }

    /// A resubscription keeps the original id of the first purchase, which may be of years ago.
    func testTheRenewalOfAResubscriptionSoldByTheSheetIsFinished() async {
        let (old, back, next) = (newId(), newId(), newId())
        _ = await buy(FakeTransaction(id: back, originalID: old, isRenewalReason: false))

        let count = await receive(renewal(next, of: old))

        XCTAssertEqual(count, 1)
    }

    func testTheRenewalOfASaleApprovedLaterIsFinished() async {
        let (first, second) = (newId(), newId())
        open(daysAgo: 1, pending: true)
        _ = await receive(FakeTransaction(id: first, originalID: first))

        let count = await receive(renewal(second, of: first))

        XCTAssertEqual(count, 1)
    }

    /// Left open on purpose by an earlier version, and delivered again at every launch.
    func testARenewalAlreadyRecordedIsFinishedWhenItComesBack() async {
        let (first, second) = (newId(), newId())
        _ = await buy(FakeTransaction(id: first, originalID: first))
        ledger.markEmitted(String(second))
        let sent = spy.sent

        let count = await receive(renewal(second, of: first))

        XCTAssertEqual(count, 1)
        XCTAssertEqual(spy.sent, sent)
    }

    func testARenewalNotRecordedStaysOpen() async {
        let (first, second) = (newId(), newId())
        _ = await buy(FakeTransaction(id: first, originalID: first))
        spy.accepts = false

        let count = await receive(renewal(second, of: first))

        XCTAssertEqual(count, 0)
        XCTAssertFalse(ledger.wasEmitted(String(second)))
    }

    /// Sold by the app or by another SDK: recorded once, and who sold it finishes it.
    func testTheRenewalOfASubscriptionSoldElsewhereStaysOpen() async {
        let (first, second) = (newId(), newId())
        let onPurchase = await receive(FakeTransaction(id: first, originalID: first))

        let onRenewal = await receive(renewal(second, of: first))

        XCTAssertEqual(onPurchase, 0)
        XCTAssertEqual(onRenewal, 0)
        XCTAssertEqual(spy.sent, ["\(first):completed:current", "\(second):renewed:current"].sorted())
    }

    /// Tapping buy on what another SDK sold does not make the subscription ours.
    func testARenewalHandedBackByTheSheetDoesNotMakeTheSubscriptionOurs() async {
        let (first, second, third) = (newId(), newId(), newId())
        _ = await buy(renewal(second, of: first))

        let count = await receive(renewal(third, of: first))

        XCTAssertEqual(count, 0)
    }

    /// iOS 15 and 16 may not say what it is: in doubt it stays open.
    func testWithoutTheReasonTheRenewalStaysOpen() async {
        let (first, second) = (newId(), newId())
        _ = await buy(FakeTransaction(id: first, originalID: first))

        let count = await receive(renewal(second, of: first, reason: nil))

        XCTAssertEqual(count, 0)
    }

    /// iOS 15 and 16 may not say it: a new sale is not lost for that.
    func testWithoutTheReasonTheSheetSells() async {
        let id = newId()

        let result = await buy(FakeTransaction(id: id, originalID: 2))

        XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
    }

    func testAResubscriptionFromTheSheetIsASale() async {
        let id = newId()

        let result = await buy(FakeTransaction(id: id, originalID: 2, isRenewalReason: false))

        XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
        XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "pw")
    }

    func testFamilySharingFromTheSheetIsARestore() async {
        let id = newId()

        let result = await buy(FakeTransaction(id: id, originalID: id, ownershipType: .familyShared))

        XCTAssertTrue(result.success)
        XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished.value, 0)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    // MARK: - The sheet and the listener deliver the same transaction

    func testTheListenerDuringTheSheet() async {
        for isRenewal in [false, true] {
            setSpy()
            let id = newId()
            let transaction = sheetTransaction(id, isRenewal: isRenewal)
            let service = service!

            let result = await buy(transaction, during: {
                await service.process(service.incoming(transaction, type: .renewed))
            })

            XCTAssertEqual(PaywallPurchaseStatus(result), isRenewal ? .restored : .purchased)
            assertRecordedOnce(id, isRenewal)
        }
    }

    /// The listener still records it when the sheet answers.
    func testTheListenerIsStillRecordingWhenTheSheetAnswers() async {
        for isRenewal in [false, true] {
            setSpy()
            spy.onRecord = { try? await Task.sleep(nanoseconds: 200_000_000) }
            let id = newId()
            let transaction = sheetTransaction(id, isRenewal: isRenewal)
            let service = service!

            _ = await buy(transaction, during: {
                Task { await service.process(service.incoming(transaction, type: .renewed)) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            })

            assertRecordedOnce(id, isRenewal)
        }
    }

    func testTheListenerAfterTheSheet() async {
        for isRenewal in [false, true] {
            setSpy()
            let id = newId()
            let transaction = sheetTransaction(id, isRenewal: isRenewal)

            _ = await buy(transaction)
            await service.process(service.incoming(transaction, type: .renewed))

            assertRecordedOnce(id, isRenewal)
        }
    }

    /// A cancelled caller still waits for who is recording, and never past the limit.
    func testACancelledCallerWaitsForTheRecording() async {
        let service = service!
        let finished = finished
        let sale = SaleFacts(productId: "p", transactionId: "t1", price: 9.9, currency: "BRL")
        spy.onRecord = { try? await Task.sleep(nanoseconds: 300_000_000) }
        let listener = Task { await service.settle(sale, paywallId: nil, variantId: nil, finish: {}) }
        try? await Task.sleep(nanoseconds: 50_000_000)

        let sheet = Task {
            await service.settle(sale, paywallId: nil, variantId: nil, finish: { finished.add() })
        }
        sheet.cancel()

        let settled = await sheet.value
        XCTAssertTrue(settled)
        XCTAssertEqual(finished.value, 1)
        _ = await listener.value
        XCTAssertEqual(spy.sent, ["t1:completed:current"])

        XCTAssertTrue(ledger.claim("t2"))
        let stuck = SaleFacts(productId: "p", transactionId: "t2", price: 9.9, currency: "BRL")
        let began = Date()
        let waiting = Task { await service.settle(stuck, paywallId: nil, variantId: nil, finish: {}) }
        waiting.cancel()
        let recorded = await waiting.value
        XCTAssertFalse(recorded)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }

    private func sheetTransaction(_ id: UInt64, isRenewal: Bool) -> FakeTransaction {
        let finished = finished
        return FakeTransaction(
            id: id, originalID: isRenewal ? 2 : id, isRenewalReason: isRenewal, onFinish: { finished.add() }
        )
    }

    private func setSpy() {
        spy = RecordingBatcher()
        service = makeService()
        finishedBefore = finished.value
    }

    private func assertRecordedOnce(_ id: UInt64, _ isRenewal: Bool, line: UInt = #line) {
        XCTAssertEqual(spy.sent.map { String($0.prefix { $0 != ":" }) }, [String(id)], line: line)
        XCTAssertEqual(finished.value - finishedBefore, 1, line: line)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()), line: line)
    }

    // MARK: - The sheet hands back an expired period

    /// A weekly renewal that expired an hour ago.
    private func lapsed(_ id: UInt64, token: UUID? = nil, isRenewal: Bool = true) -> FakeTransaction {
        FakeTransaction(
            id: id, originalID: isRenewal ? 2 : id, purchaseDate: Date().addingTimeInterval(-7 * 86_400 - hour),
            appAccountToken: token, isRenewalReason: isRenewal, expirationDate: Date().addingTimeInterval(-hour)
        )
    }

    /// The store: hands back what is still open, the newest first, and only then sells `sale`.
    private func buyFromStore(
        open transactions: [FakeTransaction], sale: FakeTransaction?, active: [FakeTransaction] = []
    ) async -> (result: PurchaseResult, sheets: Int, closed: [UInt64]) {
        let store = OpenStore(transactions)
        let sheets = Counter()
        service.productLookup = { _ in ["product"] }
        service.storeEntitlements = { active.map { ($0, "jws") } }
        service.storeSheet = { _, _ in
            sheets.add()
            guard var next = store.first ?? sale else { throw PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled) }
            let id = next.id
            next.onFinish = { store.close(id) }
            return (next, "jws")
        }
        let result = await service.purchase(productId: "p", distinctId: "buyer", paywallId: "pw", variantId: "v")
        return (result, sheets.value, store.closed)
    }

    /// Reinstalled, or another user: nothing here says who sold the renewals.
    func testExpiredRenewalsStillOpenDoNotBlockANewPurchase() async {
        for token in [nil, UUID()] {
            setSpy()
            let old = [newId(), newId(), newId()]
            let new = newId()

            let bought = await buyFromStore(
                open: old.map { lapsed($0, token: token) }, sale: FakeTransaction(id: new, originalID: 2, isRenewalReason: false)
            )

            XCTAssertEqual(PaywallPurchaseStatus(bought.result), .purchased)
            XCTAssertEqual(bought.result.purchase?.transactionId, String(new))
            XCTAssertEqual(bought.sheets, 4)
            XCTAssertEqual(bought.closed, old + [new])
            XCTAssertEqual(spy.sent, (old.map { "\($0):renewed:buyer" } + ["\(new):completed:buyer"]).sorted())
            XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "pw")
        }
    }

    func testAnExpiredRenewalGivesNoAccessWhenTheSheetIsCancelled() async {
        let old = newId()

        let bought = await buyFromStore(open: [lapsed(old, token: UUID())], sale: nil)

        XCTAssertEqual(PaywallPurchaseStatus(bought.result), .cancelled)
        XCTAssertEqual(bought.closed, [old])
        XCTAssertEqual(spy.sent, ["\(old):renewed:buyer"])
    }

    /// Bought on this Apple ID before, never finished, and expired since.
    func testAnExpiredFirstPurchaseStillOpenDoesNotBlockANewOne() async {
        service.isOpenInStore = { _ in true }
        let old = newId()
        let new = newId()

        let bought = await buyFromStore(
            open: [lapsed(old, token: UUID(), isRenewal: false)],
            sale: FakeTransaction(id: new, originalID: old, isRenewalReason: false)
        )

        XCTAssertEqual(bought.result.purchase?.transactionId, String(new))
        XCTAssertEqual(bought.closed, [old, new])
    }

    /// Billing grace period: past the date, but the store still gives access.
    func testAnExpiredRenewalThatStillGivesAccessIsRestored() async {
        let id = newId()
        let renewal = lapsed(id, token: UUID())

        let bought = await buyFromStore(open: [renewal], sale: nil, active: [renewal])

        XCTAssertEqual(PaywallPurchaseStatus(bought.result), .restored)
        XCTAssertEqual(bought.sheets, 1)
        XCTAssertEqual(bought.closed, [])
    }

    /// Clock ahead of the store: what was just paid looks expired and must not be charged again.
    func testANewPurchaseThatLooksExpiredIsNotAskedForAgain() async {
        let id = newId()
        let sale = FakeTransaction(
            id: id, originalID: 2, isRenewalReason: false, expirationDate: Date().addingTimeInterval(-hour)
        )

        let bought = await buyFromStore(open: [], sale: sale)

        XCTAssertEqual(PaywallPurchaseStatus(bought.result), .purchased)
        XCTAssertEqual(bought.sheets, 1)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
    }

    /// The store does not answer what is active, or hands back the same period even closed.
    func testWithoutProofTheAnswerOfTheStoreStands() async {
        let id = newId()
        service.storeTimeoutMs = 50
        service.productLookup = { _ in ["product"] }
        service.storeEntitlements = {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return []
        }
        let sheets = Counter()
        let old = lapsed(id, token: UUID())
        service.storeSheet = { _, _ in
            sheets.add()
            return (old, "jws")
        }

        let silent = await service.purchase(productId: "p", distinctId: "buyer")
        XCTAssertEqual(PaywallPurchaseStatus(silent), .restored)
        XCTAssertEqual(sheets.value, 1)

        service.storeEntitlements = { [] }
        let stubborn = await service.purchase(productId: "p", distinctId: "buyer")
        XCTAssertEqual(PaywallPurchaseStatus(stubborn), .restored)
        XCTAssertEqual(sheets.value, 3)
        XCTAssertEqual(spy.sent, ["\(id):renewed:buyer"])
    }

    // MARK: - The sheet hands back an earlier purchase

    private let hour: TimeInterval = 3600

    /// A lifetime purchase of three hours ago.
    private func earlier(_ id: UInt64, token: UUID? = nil) -> FakeTransaction {
        FakeTransaction(id: id, originalID: id, purchaseDate: Date().addingTimeInterval(-3 * hour), appAccountToken: token)
    }

    func testAnEarlierPurchaseIsNotANewSale() async {
        service.isOpenInStore = { _ in false }

        let result = await buy(earlier(newId()))

        XCTAssertTrue(result.success)
        XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    /// A lifetime product bought again through the public API.
    func testALifetimeBoughtAgainIsASuccessWithoutASale() async {
        service.isOpenInStore = { _ in false }
        for isRecorded in [false, true] {
            let lifetime = earlier(newId())
            if isRecorded { ledger.markEmitted(String(lifetime.id)) }
            service.productLookup = { _ in ["product"] }
            service.storeSheet = { _, _ in (lifetime, "jws") }

            let result = await service.purchase(productId: "p", distinctId: "buyer")

            XCTAssertTrue(result.success)
            XCTAssertTrue(result.restored)
            XCTAssertEqual(result.purchase?.transactionId, String(lifetime.id))
            XCTAssertTrue(spy.sent.isEmpty)
        }

        let id = newId()
        let sale = await buy(FakeTransaction(id: id, originalID: id))
        XCTAssertTrue(sale.success)
        XCTAssertFalse(sale.restored)
    }

    // MARK: - The store does not answer

    func testARestoreDoesNotWaitForeverForTheStore() async {
        service.storeTimeoutMs = 50
        service.storeEntitlements = {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return []
        }
        let start = Date()
        let none = await service.restore(distinctId: nil)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertTrue(none.isEmpty)

        service.storeTimeoutMs = 10_000
        let lifetime = earlier(newId())
        service.storeEntitlements = { [(transaction: lifetime, jws: "jws")] }
        let found = await service.restore(distinctId: nil)
        XCTAssertEqual(found.map { $0.transactionId }, [String(lifetime.id)])
        XCTAssertEqual(found.first?.receipt, "jws")
    }

    /// Reinstalled app or another device: the server does not know this user yet, the store does.
    func testTheAppRestoreAsksTheStoreToo() async throws {
        let sleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        defer { RetryTiming.sleep = sleep }
        let client = PaywalloClient.shared
        try await client.initialize(PaywalloInitConfig(
            appKey: "pk_test_restore",
            apiUrl: "http://127.0.0.1:1",
            debug: false,
            autoStartSession: false,
            notifications: false
        ))
        let sync = client.subscriptionManager.syncStore
        client.subscriptionManager.syncStore = {}
        defer { client.subscriptionManager.syncStore = sync }
        // A user no other test, run in parallel, saved a subscription for.
        await client.reset()
        let iap = try XCTUnwrap(client.iapService)
        iap.storeEntitlements = { [] }
        let nothing = try await client.restorePurchases()
        XCTAssertFalse(nothing.success)

        let lifetime = earlier(newId())
        iap.storeEntitlements = { [(transaction: lifetime, jws: "jws")] }
        let found = try await client.restorePurchases()
        XCTAssertTrue(found.success)
        XCTAssertEqual(found.restoredProducts, [lifetime.productID])
        await client.fullReset()
    }

    func testAFinishThatHangsDoesNotLoseTheSale() async {
        StoreKitManager.shared.finishTimeoutMs = 50
        defer { StoreKitManager.shared.finishTimeoutMs = 10_000 }
        let id = newId()
        let hung = FakeTransaction(
            id: id, originalID: id, onFinish: { try? await Task.sleep(nanoseconds: 5_000_000_000) }
        )
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in (hung, "jws") }

        let start = Date()
        let result = await service.purchase(productId: "p", distinctId: "buyer")

        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertTrue(result.success)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])

        // Still open in the store, it comes back on the next launch.
        relaunch()
        await service.process(service.incoming(hung, type: .renewed))
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"], "recorded once")
    }

    func testAnEarlierPurchaseAlreadyRecordedIsOnlyFinished() async {
        let id = newId()
        ledger.markEmitted(String(id))

        let result = await buy(earlier(id))

        XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
        XCTAssertTrue(spy.sent.isEmpty)
        XCTAssertEqual(finished.value, 1)
    }

    func testALostSaleGoesToThePaywallThatMadeIt() async {
        service.isOpenInStore = { _ in false }
        for pending in [true, false] {
            let id = newId()
            ledger.recordIntent(
                "p", distinctId: "first", paywallId: "old", at: Date().addingTimeInterval(-3 * hour - 10)
            )
            if pending { ledger.markPending("p") }

            let result = await buy(earlier(id))

            XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
            XCTAssertTrue(spy.sent.contains("\(id):completed:first"))
            XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "old")
        }
    }

    /// Nothing recorded, but the store still waits for it: in doubt it is a sale.
    func testAnEarlierPurchaseStillOpenIsASale() async {
        service.isOpenInStore = { _ in true }
        let id = newId()

        let result = await buy(earlier(id))

        XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
    }

    func testAStoreThatDoesNotAnswerDoesNotHoldTheSale() async {
        service.isOpenInStore = { _ in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            return false
        }
        let began = Date()

        let result = await buy(earlier(newId()))

        XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }

    // MARK: - Another account of the same Apple ID

    func testEveryUpdateOfAnotherAccountGoesOutMarkedAndStaysOpen() async {
        let token = UUID()
        for _ in 0..<2 {
            await service.process(delivery("a", isPurchase: false, token: token))
            await service.process(delivery("b", .refunded, token: token))
            await service.process(delivery("c", .canceled, token: token))
        }

        XCTAssertEqual(spy.sent, ["a:renewed:current", "b:refunded:current", "c:canceled:current"])
        XCTAssertEqual(spy.others.sorted(), ["a", "b", "c"])
        XCTAssertEqual(finished.value, 0)
    }

    func testTheSheetHandsBackThePurchaseOfAnotherAccount() async {
        for isRenewal in [false, true] {
            setSpy()
            ledger.recordIntent("p", distinctId: "waiting")
            ledger.markPending("p")
            let id = newId()
            let transaction = FakeTransaction(
                id: id, originalID: isRenewal ? 2 : id, appAccountToken: UUID(), isRenewalReason: isRenewal
            )

            let result = await buy(transaction)
            _ = await buy(transaction)

            XCTAssertTrue(result.success)
            XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
            XCTAssertEqual(spy.sent, ["\(id):\(isRenewal ? "renewed" : "completed"):buyer"])
            XCTAssertEqual(spy.others, [String(id)])
            XCTAssertNil(spy.last?["paywall_id"])
            XCTAssertEqual(finished.value, 0)
            XCTAssertEqual(ledger.intent(productId: "p", purchaseDate: Date())?.distinctId, "waiting")
        }
    }

    func testARenewalGoesToTheUserOfThisDeviceWhoBought() async {
        let token = UUID()
        ledger.recordIntent("p", distinctId: token.uuidString)
        ledger.clearIntent("p")

        await service.process(delivery("r", isPurchase: false, token: token))
        let id = newId()
        let result = await buy(FakeTransaction(id: id, originalID: 2, appAccountToken: token, isRenewalReason: true))

        XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
        XCTAssertEqual(spy.sent, ["\(id):renewed:\(token.uuidString)", "r:renewed:\(token.uuidString)"].sorted())
        XCTAssertTrue(spy.others.isEmpty)
        ledger.forgetBuyer(token.uuidString)
        await service.process(delivery("r2", isPurchase: false, token: token))
        XCTAssertTrue(spy.sent.contains("r2:renewed:current"), "deleteUserData() forgets who bought")
        XCTAssertEqual(spy.others, ["r2"])
    }

    /// A known buyer does not make it old: the age does.
    func testANewPurchaseUnderTheTokenOfAKnownBuyerIsASale() async {
        let token = UUID()
        ledger.recordIntent("p", distinctId: token.uuidString)
        ledger.clearIntent("p")
        let id = newId()

        let result = await buy(FakeTransaction(id: id, originalID: id, appAccountToken: token))

        XCTAssertEqual(PaywallPurchaseStatus(result), .purchased)
        XCTAssertEqual(spy.sent, ["\(id):completed:\(token.uuidString)"])
        XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "pw")
        XCTAssertNil(spy.last?["other_account"])
        XCTAssertEqual(finished.value, 1)

        setSpy()
        service.isOpenInStore = { _ in true }
        let old = await buy(earlier(newId(), token: token))
        XCTAssertEqual(PaywallPurchaseStatus(old), .restored)
        XCTAssertEqual(spy.sent.count, 1)
        XCTAssertNil(spy.last?["paywall_id"])
    }

    func testDeletingTheUserForgetsTheOpenPurchases() async {
        for slot in ["attempt", "pending", "failed"] {
            setSpy()
            ledger.recordIntent("p", distinctId: "erased")
            ledger.recordIntent("other", distinctId: "kept")
            if slot == "pending" { ledger.markPending("p") }
            if slot == "failed" { ledger.markFailed("p") }

            ledger.forgetBuyer("erased")
            await service.process(delivery(slot))

            XCTAssertEqual(spy.sent, ["\(slot):completed:current"])
            XCTAssertEqual(spy.others, [slot], "without a token, it still is not the current user's")
            XCTAssertEqual(finished.value - finishedBefore, 1, "started here")
            XCTAssertNil(spy.last?["paywall_id"])
            let reopened = PurchaseLedger(storage: storage)
            XCTAssertNil(reopened.intent(productId: "p", purchaseDate: Date()), slot)
            XCTAssertEqual(reopened.intent(productId: "other", purchaseDate: Date())?.distinctId, "kept", slot)
        }
    }

    func testAPendingPurchaseOfAnErasedUserIsFinished() async {
        let token = UUID()
        ledger.recordIntent("p", distinctId: token.uuidString)
        ledger.markPending("p")
        ledger.forgetBuyer(token.uuidString)

        await service.process(delivery("another", token: UUID()))
        XCTAssertEqual(finished.value, 0, "started by someone else")
        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["another:completed:current", "t1:completed:current"])
        XCTAssertEqual(spy.others.sorted(), ["another", "t1"])
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(storage.get(PurchaseLedger.storageKey)?.contains(token.uuidString), false)
    }

    func testTheSheetAnswersAfterItsUserWasErased() async {
        for token in [UUID(), nil] {
            for isConsumable in [false, true] {
                setSpy()
                let user = token?.uuidString ?? "plain-id"
                // Each round needs its own ledger: an erased user does not come back.
                ledger = PurchaseLedger(storage: storage)
                service = makeService()
                let id = newId()
                let erasing = ledger!
                let finished = finished
                let transaction = FakeTransaction(
                    id: id, originalID: id, isConsumable: isConsumable, appAccountToken: token,
                    onFinish: { finished.add() }
                )
                service.productLookup = { _ in ["product"] }
                service.storeSheet = { _, _ in
                    erasing.forgetBuyer(user)
                    return (transaction, "jws")
                }

                let result = await service.purchase(
                    productId: "p", distinctId: user, paywallId: "pw", variantId: "v"
                )

                XCTAssertEqual(PaywallPurchaseStatus(result), .restored)
                XCTAssertEqual(spy.sent, ["\(id):completed:current"])
                XCTAssertEqual(spy.others, [String(id)])
                XCTAssertNil(spy.last?["paywall_id"])
                XCTAssertEqual(finished.value - finishedBefore, 1)
                XCTAssertEqual(storage.get(PurchaseLedger.storageKey)?.contains(user), false)
            }
        }
    }

    /// Its price was missing, so it never went out before the user was erased.
    func testASaleNeverRecordedOfAnErasedUserIsNotTheCurrentUsers() async {
        ledger.markOwned("t1")

        await service.process(delivery("t1", token: UUID()))

        XCTAssertEqual(spy.others, ["t1"])
    }

    /// Old installs keep a `distinctId` apart from the anonymous id that went as the token.
    func testTheTokenOfTheAnonymousIdIsTheCurrentUser() async {
        let token = UUID()
        service.anonId = { "$paywallo_anon:\(token.uuidString)" }

        await service.process(delivery("t1", token: token))

        XCTAssertEqual(spy.sent, ["t1:completed:current"])
        XCTAssertTrue(spy.others.isEmpty)
    }

    /// The refund of a sale made by this SDK is ours whatever its token.
    func testTheRefundOfOurSaleIsNotOfAnotherAccount() async {
        ledger.markOwned("t1")
        ledger.markEmitted("t1")

        await service.process(delivery("t1", .refunded, token: UUID()))

        XCTAssertEqual(spy.sent, ["t1:refunded:current"])
        XCTAssertTrue(spy.others.isEmpty)
    }

    // MARK: - The buyer is who taps

    func testAPendingPurchaseWithoutAnIdIsOfWhoTapped() async {
        var user = "first"
        service.setTransactionEmitter(
            TransactionEmitter(batcher: spy, productProvider: { _ in nil }, distinctIdProvider: { user })
        )
        await service.legacyMigration?.value
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in throw PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase) }
        let result = await service.purchase(productId: "p", distinctId: nil)
        XCTAssertTrue(result.pending)
        user = "second"

        await service.process(delivery("t1"))

        XCTAssertEqual(spy.sent, ["t1:completed:first"])
        XCTAssertTrue(spy.others.isEmpty)
        XCTAssertEqual(finished.value, 1)
    }

    func testTheOldApiAfterACancelOnThePaywallIsNotOfThatPaywall() async {
        ledger.recordIntent("p", distinctId: "buyer", paywallId: "pw", variantId: "v")
        ledger.markFailed("p")
        let id = newId()
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in (FakeTransaction(id: id, originalID: id), "jws") }

        let result = await service.purchase(productId: "p", distinctId: "buyer")

        XCTAssertTrue(result.success)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
        XCTAssertNil(spy.last?["paywall_id"])
    }

    /// The first sheet was given up on and the next user tapped the same product.
    func testTheChargeOfAReplacedSheetIsOfItsBuyer() async {
        for answersLate in [false, true] {
            setSpy()
            let first = UUID()
            let second = UUID()
            let replaced = ledger.recordIntent("p", distinctId: first.uuidString, paywallId: "old")
            ledger.recordIntent("p", distinctId: second.uuidString, paywallId: "new")
            if answersLate {
                _ = service.failed(
                    PurchaseErrorFactory.create(PurchaseErrorCode.pendingPurchase),
                    productId: "p", paywallId: "old", attempt: replaced
                )
            }
            XCTAssertEqual(
                ledger.intent(productId: "p", purchaseDate: Date(), accountToken: second)?.paywallId, "new"
            )

            let id = "late-\(answersLate)"
            await service.process(delivery(id, token: first))

            XCTAssertEqual(spy.sent, ["\(id):completed:\(first.uuidString)"])
            XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "old")
            XCTAssertTrue(spy.others.isEmpty)
            XCTAssertEqual(finished.value - finishedBefore, 1)
        }
    }

    func testAPurchaseThatCannotBeSavedDoesNotOpenTheSheet() async {
        ledger = PurchaseLedger(storage: ReadOnlyStorage(service: suite, defaults: UserDefaults(suiteName: suite)!))
        service = makeService()
        let opened = Counter()
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in
            opened.add()
            return (FakeTransaction(), "jws")
        }

        let result = await service.purchase(productId: "p", distinctId: "buyer", paywallId: nil, variantId: nil)

        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, PurchaseErrorCode.purchaseFailed)
        XCTAssertEqual(opened.value, 0)
        XCTAssertNil(ledger.intent(productId: "p", purchaseDate: Date()))
    }

    // MARK: - What iOS 15 and 16 do not say

    /// The app died with the sheet open: the only trace is the attempt on disk.
    func testAResubscriptionWithoutTheReasonAnswersTheOpenPurchase() async {
        let finished = finished
        ledger.recordIntent("p", distinctId: "buyer", paywallId: "pw")
        let id = newId()
        let resubscription = FakeTransaction(id: id, originalID: 2, onFinish: { finished.add() })

        await service.process(service.incoming(resubscription, type: .renewed))

        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
        XCTAssertEqual(spy.last?["paywall_id"]?.value as? String, "pw")
        XCTAssertEqual(finished.value, 1)

        // Days after the tap it may be the renewal of what was approved.
        open(daysAgo: 8, pending: true)
        let renewal = newId()
        await service.process(service.incoming(FakeTransaction(id: renewal, originalID: 2), type: .renewed))

        XCTAssertTrue(spy.sent.contains("\(renewal):renewed:current"))
    }

    func testAnIntroductoryOfferWithoutItsPriceWaits() async {
        let product = PaywalloSDK.Product(
            productId: "p", title: "Pro", description: "", price: "39.90", priceValue: 39.9,
            currency: "BRL", localizedPrice: "R$ 39,90", type: .subscription
        )
        service.setTransactionEmitter(
            TransactionEmitter(batcher: spy, productProvider: { _ in product }, distinctIdProvider: { "current" })
        )
        var intro = FakeTransaction(price: nil, appliedOfferType: .introductory, offerPaymentMode: "payAsYouGo")

        let unknown = SaleFacts(transaction: intro, storeProduct: nil, cached: product)
        let early = await service.settle(unknown, paywallId: nil, variantId: nil, finish: {})
        XCTAssertFalse(early)
        XCTAssertTrue(spy.sent.isEmpty)

        intro.price = 1.9
        let known = SaleFacts(transaction: intro, storeProduct: nil, cached: product)
        let later = await service.settle(known, paywallId: nil, variantId: nil, finish: {})
        XCTAssertTrue(later)
        XCTAssertEqual(spy.last?["amount"]?.value as? Double ?? 0, 1.9, accuracy: 0.001)
    }

    // MARK: - Restore on a paywall

    func testAnySubscriptionRestoresButAOneTimePurchaseMustBeOfThePaywall() {
        func counts(_ id: String, _ isSubscription: Bool) -> Bool {
            IAPService.countsAsRestored(id, isSubscription: isSubscription, on: ["sold"])
        }
        XCTAssertTrue(counts("elsewhere", true))
        XCTAssertTrue(counts("sold", false))
        XCTAssertFalse(counts("elsewhere", false))
    }

    // MARK: - Consumables

    /// Approved with the paywall open, which already handed it over.
    func testWhatTheOpenPaywallAlreadyGotIsNotBoughtAgain() async {
        for isConsumable in [true, false] {
            setSpy()
            open(daysAgo: 0, pending: true)
            let id = newId()
            let transaction = FakeTransaction(id: id, originalID: id, isConsumable: isConsumable)
            var approved: [String] = []
            let service = service!
            let stop = service.onPurchaseApproved { productId, buyer in
                approved.append(productId)
                service.confirmReceipt(productId, by: buyer)
            }
            defer { stop() }
            await service.process(service.incoming(transaction, type: .renewed))
            XCTAssertEqual(approved, ["p"])

            let again = await buy(transaction)

            XCTAssertEqual(PaywallPurchaseStatus(again), isConsumable ? .failed : .restored)
            XCTAssertEqual(spy.sent, ["\(id):completed:buyer"])
        }
    }

    private func coins() -> FakeTransaction {
        let id = newId()
        return FakeTransaction(id: id, originalID: id, isConsumable: true)
    }

    private func relaunch() {
        ledger = PurchaseLedger(storage: storage)
        service = makeService()
    }

    /// Taps to buy and closes the store sheet.
    private func cancel(_ productId: String, by distinctId: String) async -> PurchaseResult {
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in throw PurchaseErrorFactory.create(PurchaseErrorCode.userCancelled) }
        return await service.purchase(productId: productId, distinctId: distinctId, paywallId: "pw", variantId: "v")
    }

    /// The paywall was closed by force and the store only answered later.
    func testAConsumablePaidWithThePaywallGoneReachesTheNextTap() async {
        for fromTheSheet in [true, false] {
            setSpy()
            let paid = coins()
            if fromTheSheet {
                _ = await buy(paid, needsReceipt: true)
            } else {
                open(daysAgo: 0)
                await service.process(service.incoming(paid, type: .renewed))
            }
            relaunch()
            let opened = Counter()

            let next = await buy(coins(), during: { opened.add() }, needsReceipt: true)

            XCTAssertEqual(opened.value, 0, "charged again")
            XCTAssertEqual(PaywallPurchaseStatus(next), .purchased)
            XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
            XCTAssertEqual(spy.sent, ["\(paid.id):completed:buyer"])

            service.confirmReceipt("p", by: "buyer")
            relaunch()
            let another = await buy(coins(), during: { opened.add() })
            XCTAssertEqual(opened.value, 1, "delivered once")
            XCTAssertNotEqual(another.purchase?.transactionId, String(paid.id))
        }
    }

    /// After `reset()` the id that paid never taps again.
    func testAPaidConsumableGoesOnceToWhoeverTaps() async {
        for isErased in [false, true] {
            setSpy()
            open(daysAgo: 0, pending: true)
            let paid = coins()
            await service.process(service.incoming(paid, type: .renewed))
            if isErased { ledger.forgetBuyer("buyer") }
            relaunch()

            let next = await cancel("p", by: "someone else")

            XCTAssertTrue(next.success)
            XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
            XCTAssertEqual(spy.sent, ["\(paid.id):completed:buyer"], "the sale stays of who paid")
            let again = await cancel("p", by: "buyer")
            XCTAssertEqual(PaywallPurchaseStatus(again), .cancelled, "delivered once")
        }
    }

    /// Approved for another user while this sheet was open, and nobody took it.
    func testTheSheetHandsOverTheConsumableNobodyTook() async {
        open(daysAgo: 0, pending: true, buyer: "first")
        let paid = coins()
        let service = service!

        let result = await buy(paid, during: { await service.process(service.incoming(paid, type: .renewed)) })

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.purchase?.transactionId, String(paid.id))
        XCTAssertEqual(spy.sent, ["\(paid.id):completed:first"])
        let again = await buy(paid)
        XCTAssertFalse(again.success, "delivered once")
    }

    func testAConsumableNotHandedOverNeverExpires() async {
        ledger.owe("old", productId: "p", purchaseDate: Date().addingTimeInterval(-400 * 86_400))
        for index in 0...500 { ledger.owe("t\(index)", productId: "other", purchaseDate: Date()) }
        relaunch()

        let next = await cancel("p", by: "buyer")

        XCTAssertEqual(next.purchase?.transactionId, "old")
    }

    /// The store call hangs, but the listener brings the purchase.
    func testAnAbandonedConsumableIsFreeOnceItIsPaid() async throws {
        _ = try XCTUnwrap(service.beginPurchase("p"))
        service.abandonPurchase()
        open(daysAgo: 0)
        XCTAssertNil(service.beginPurchase("p"))
        let paid = coins()

        await service.process(service.incoming(paid, type: .renewed))
        let next = await cancel("p", by: "buyer")

        XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
        XCTAssertNil(service.beginPurchase("p"), "the store call still hangs")
    }

    func testATapOnAnotherProductDoesNotSpendAPaidConsumable() async {
        open(daysAgo: 0, pending: true)
        let paid = coins()
        // The open paywall sells something else.
        let stop = service.onPurchaseApproved { _, _ in }
        await service.process(service.incoming(paid, type: .renewed))
        stop()

        let other = await cancel("other", by: "buyer")
        XCTAssertEqual(PaywallPurchaseStatus(other), .cancelled)
        let next = await cancel("p", by: "buyer")

        XCTAssertTrue(next.success)
        XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
    }

    /// The task of the screen that called `purchase()` was cancelled with the sheet open.
    func testAConsumablePaidWithTheCallerGoneReachesTheNextTapOnce() async {
        let paid = coins()
        let opened = Counter()
        let service = service!
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in
            opened.add()
            try? await Task.sleep(nanoseconds: 200_000_000)
            return (paid, "jws")
        }
        let screen = Task { await service.purchase(productId: "p", distinctId: "buyer") }
        for _ in 0..<200 where opened.value == 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        screen.cancel()
        let gone = await screen.value
        XCTAssertFalse(gone.success, "nobody took it")
        XCTAssertTrue(gone.pending)
        XCTAssertEqual(spy.sent, ["\(paid.id):completed:buyer"])
        relaunch()

        let next = await buy(coins(), during: { opened.add() })

        XCTAssertEqual(opened.value, 1, "charged again")
        XCTAssertEqual(PaywallPurchaseStatus(next), .purchased)
        XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
        let another = await buy(coins(), during: { opened.add() })
        XCTAssertEqual(opened.value, 2, "delivered once")
        XCTAssertNotEqual(another.purchase?.transactionId, String(paid.id))
    }

    func testTheReceiptOfAnotherUserDoesNotSpendAPaidConsumable() async {
        open(daysAgo: 0, pending: true)
        let paid = coins()
        var buyers: [String?] = []
        let stop = service.onPurchaseApproved { _, buyer in buyers.append(buyer) }
        await service.process(service.incoming(paid, type: .renewed))
        stop()
        XCTAssertEqual(buyers, ["buyer"])

        service.confirmReceipt("p", by: "someone else")
        let next = await cancel("p", by: "buyer")

        XCTAssertEqual(next.purchase?.transactionId, String(paid.id))
    }

    func testARefundedConsumableIsNotHandedOver() async {
        open(daysAgo: 0)
        let paid = coins()
        await service.process(service.incoming(paid, type: .renewed))
        await service.process(service.incoming(paid, type: .refunded))

        let next = await cancel("p", by: "buyer")

        XCTAssertFalse(next.success)
    }

    func testTheSameConsumableIsNotDeliveredTwice() async {
        let id = newId()
        let coins = FakeTransaction(id: id, originalID: id, isConsumable: true)
        spy.accepts = false
        let first = await buy(coins)
        spy.accepts = true

        let second = await buy(coins)

        XCTAssertTrue(first.success)
        XCTAssertFalse(second.success)
        XCTAssertEqual(second.error?.code, PurchaseErrorCode.purchaseFailed)
        XCTAssertEqual(spy.sent, ["\(id):completed:buyer"], "the sale is recorded all the same")
        let third = await buy(FakeTransaction(id: newId(), originalID: 5, isConsumable: true))
        XCTAssertTrue(third.success)
    }

    /// Open, it would come back in place of every new purchase. Only the sheet finishes it.
    func testTheConsumableOfAnotherAccountIsFinishedByTheSheet() async {
        let id = newId()
        let finished = finished
        let coins = FakeTransaction(
            id: id, originalID: id, isConsumable: true, appAccountToken: UUID(), onFinish: { finished.add() }
        )
        spy.accepts = false
        _ = await buy(coins)
        XCTAssertEqual(finished.value, 0, "not before the event is recorded")
        spy.accepts = true

        await service.process(service.incoming(coins, type: .renewed))
        XCTAssertEqual(finished.value, 0)

        _ = await buy(coins)
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(spy.sent, ["\(id):completed:current"])
        XCTAssertEqual(spy.others, [String(id)])
    }

    // MARK: - Helpers of the sheet

    private var finishedBefore = 0

    /// `StoreKitManager.shared` finishes each id only once in the process.
    private func newId() -> UInt64 { UInt64.random(in: 1_000...UInt64(Int64.max)) }

    /// Taps to buy "p"; the sheet answers with `transaction` after `during`.
    private func buy(
        _ transaction: FakeTransaction, during: @escaping @Sendable () async -> Void = {}, needsReceipt: Bool = false
    ) async -> PurchaseResult {
        var answer = transaction
        let finished = finished
        answer.onFinish = { finished.add() }
        let sent = answer
        service.productLookup = { _ in ["product"] }
        service.storeSheet = { _, _ in
            await during()
            return (sent, "jws")
        }
        return await service.purchase(
            productId: "p", distinctId: "buyer", paywallId: "pw", variantId: "v", needsReceipt: needsReceipt
        )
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
