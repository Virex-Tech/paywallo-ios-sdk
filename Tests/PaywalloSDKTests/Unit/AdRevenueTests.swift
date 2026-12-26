import XCTest
@testable import PaywalloSDK

final class AdRevenueTests: XCTestCase {

    // MARK: - Helpers

    private actor Sent {
        private(set) var totals: [AdRevenueTotal] = []
        func add(_ total: AdRevenueTotal) { totals.append(total) }
    }

    private let leaving = Notification.Name("test.leaving")
    private let returning = Notification.Name("test.returning")

    private func makeAggregator(
        windowMs: Int = 60_000,
        center: NotificationCenter = NotificationCenter()
    ) -> (AdRevenueAggregator, Sent) {
        let sent = Sent()
        let aggregator = AdRevenueAggregator(
            windowMs: windowMs,
            center: center,
            appState: AppStateNotifications(leaving: [leaving], returning: returning)
        )
        aggregator.send = { await sent.add($0) }
        return (aggregator, sent)
    }

    private func total(_ micros: Int, _ currency: String = "BRL", _ network: String = "admob",
                       _ format: String = "banner", _ impressions: Int = 1) -> AdRevenueTotal {
        AdRevenueTotal(valueMicros: micros, currency: currency, network: network, format: format, impressions: impressions)
    }

    private func pause(_ ms: UInt64) async throws {
        try await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    // MARK: - Sum

    func testOneImpressionIsOneEventWithTheFiveFields() async throws {
        let (aggregator, sent) = makeAggregator()
        aggregator.add(valueMicros: 1234, currency: "BRL", network: "admob", format: "banner")
        await aggregator.flush()

        let totals = await sent.totals
        XCTAssertEqual(totals, [total(1234)])
        XCTAssertEqual(totals[0].properties.keys.sorted(),
                       ["currency", "format", "impressions", "network", "value_micros"])
    }

    func testSumsPerCurrencyNetworkAndFormat() async {
        let (aggregator, sent) = makeAggregator()
        aggregator.add(valueMicros: 1, currency: "BRL", network: "admob", format: "banner")
        aggregator.add(valueMicros: 5, currency: "brl", network: "admob", format: "banner")
        aggregator.add(valueMicros: 2, currency: "BRL", network: "admob", format: "rewarded")
        aggregator.add(valueMicros: 3, currency: "USD", network: "admob", format: "banner")
        aggregator.add(valueMicros: 4, currency: "BRL", network: "meta", format: "banner")
        await aggregator.flush()
        await aggregator.flush()

        let totals = await sent.totals
        XCTAssertEqual(totals, [
            total(6, "BRL", "admob", "banner", 2),
            total(2, "BRL", "admob", "rewarded"),
            total(3, "USD"),
            total(4, "BRL", "meta"),
        ])
    }

    func testZeroGoesOutAndInvalidInputIsIgnored() async {
        let (aggregator, sent) = makeAggregator()
        aggregator.add(valueMicros: -1, currency: "USD", network: "admob", format: "banner")
        aggregator.add(valueMicros: 1, currency: "", network: "admob", format: "banner")
        aggregator.add(valueMicros: 1, currency: "USDT", network: "admob", format: "banner")
        aggregator.add(valueMicros: 1, currency: "R$ ", network: "admob", format: "banner")
        aggregator.add(valueMicros: AdRevenueAggregator.maxMicrosPerImpression + 1, currency: "USD", network: "admob", format: "banner")
        aggregator.add(valueMicros: Int.max, currency: "USD", network: "admob", format: "banner")
        aggregator.add(valueMicros: 0, currency: "USD", network: "admob", format: "hologram")
        await aggregator.flush()

        let totals = await sent.totals
        XCTAssertEqual(totals, [total(0, "USD", "admob", "hologram")])
    }

    func testSumAboveTheServerCapIsSplitKeepingTheTotal() async {
        let (aggregator, sent) = makeAggregator()
        for micros in [150_000_000, 60_000_000, 30_000_000] {
            aggregator.add(valueMicros: micros, currency: "IDR", network: "admob", format: "rewarded")
        }
        await aggregator.flush()

        let totals = await sent.totals
        XCTAssertEqual(totals.map(\.valueMicros), [100_000_000, 100_000_000, 40_000_000])
        XCTAssertEqual(totals.map(\.impressions), [3, 1, 1])
    }

    func testAdFormatRawValuesMatchTheContract() {
        let formats: [AdFormat] = [.banner, .interstitial, .rewarded, .rewardedInterstitial, .native, .appOpen, .other]
        XCTAssertEqual(formats.map(\.rawValue),
                       ["banner", "interstitial", "rewarded", "rewarded_interstitial", "native", "app_open", "other"])
    }

    // MARK: - When it goes out

    func testSendsOnceWhenTheWindowEnds() async throws {
        let (aggregator, sent) = makeAggregator(windowMs: 150)
        aggregator.add(valueMicros: 1, currency: "USD", network: "admob", format: "banner")
        aggregator.add(valueMicros: 2, currency: "USD", network: "admob", format: "banner")
        let early = await sent.totals
        XCTAssertEqual(early, [])
        try await pause(600)

        let totals = await sent.totals
        XCTAssertEqual(totals, [total(3, "USD", "admob", "banner", 2)])
    }

    func testLeavingTheScreenSendsAtOnce() async throws {
        let center = NotificationCenter()
        let (aggregator, sent) = makeAggregator(center: center)
        aggregator.add(valueMicros: 1, currency: "USD", network: "admob", format: "banner")
        center.post(name: leaving, object: nil)
        try await pause(200)
        aggregator.add(valueMicros: 2, currency: "USD", network: "admob", format: "banner")
        try await pause(200)
        center.post(name: returning, object: nil)
        aggregator.add(valueMicros: 4, currency: "USD", network: "admob", format: "banner")
        try await pause(200)

        let totals = await sent.totals
        XCTAssertEqual(totals.map(\.valueMicros), [1, 2])
    }

    func testRevenueFromBeforeTheSdkIsReadyWaits() async throws {
        let (aggregator, sent) = makeAggregator(windowMs: 100)
        var ready = false
        aggregator.canSend = { ready }
        aggregator.add(valueMicros: 7, currency: "USD", network: "admob", format: "banner")
        try await pause(300)
        await aggregator.flush()
        let early = await sent.totals
        XCTAssertEqual(early, [])

        ready = true
        aggregator.resume()
        try await pause(500)

        let totals = await sent.totals
        XCTAssertEqual(totals, [total(7, "USD")])
    }

    func testConcurrentImpressionsAndFlushesNeverLoseNorDoubleCount() async {
        let (aggregator, sent) = makeAggregator()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for index in 0..<1_000 {
                        aggregator.add(valueMicros: 3, currency: "USD", network: "admob", format: "banner")
                        if index % 97 == 0 { await aggregator.flush() }
                    }
                }
            }
        }
        await aggregator.flush()

        let totals = await sent.totals
        XCTAssertEqual(totals.reduce(0) { $0 + $1.valueMicros }, 24_000)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.impressions }, 8_000)
    }

    func testPublicCallBeforeInitializeNeverCrashes() async {
        Paywallo.shared.trackAdRevenue(valueMicros: -5, currency: "")
        Paywallo.shared.trackAdRevenue(valueMicros: 1, currency: "usd", network: nil, format: .appOpen)
        await Paywallo.shared.flushAdRevenue()
    }

    // MARK: - Envelope and route

    private final class Routes: @unchecked Sendable {
        var posted: [Data] = []
        var stored: [Data] = []
    }

    func testAdRevenueIsStoredAsItsOwnFamilyAndOtherEventsKeepTheirRoute() async throws {
        let routes = Routes()
        let batcher = EventBatcher()
        batcher.initialize(
            post: { _, body, _, _ in routes.posted.append(body) },
            contextProvider: { IngestContext() },
            store: { _, body in routes.stored.append(body) }
        )
        await batcher.track(name: "ad_revenue", properties: total(1234).properties, priority: .critical)
        await batcher.track(name: "level_up", properties: [:])
        await batcher.flush()

        XCTAssertEqual(routes.stored.count, 1)
        XCTAssertEqual(routes.posted.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: routes.stored[0]) as? [String: Any])
        let event = try XCTUnwrap((json["events"] as? [[String: Any]])?.first)
        XCTAssertEqual(event["name"] as? String, "ad_revenue")
        let payload = try XCTUnwrap(event["payload"] as? [String: Any])
        XCTAssertEqual(payload as NSDictionary,
                       ["value_micros": 1234, "currency": "BRL", "network": "admob", "format": "banner", "impressions": 1] as NSDictionary)
    }
}

/// The durable space of ad revenue: 500 events, 24 h, retried until it gets through.
final class AdRevenueQueueTests: XCTestCase {

    private actor Server {
        var status = 200
        var delayMs: UInt64 = 0
        private(set) var received: [String] = []
        func set(status: Int) { self.status = status }
        func set(delayMs: UInt64) { self.delayMs = delayMs }
        func answer(_ body: Data) async -> (ok: Bool, status: Int) {
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            received.append(String(data: body, encoding: .utf8) ?? "")
            return (ok: status == 200, status: status)
        }
    }

    private var suiteName: String!
    private var storage: NativeStorage!
    private let key = "@paywallo:pending_ad_revenue_test"

    override func setUp() async throws {
        suiteName = "com.paywallo.sdk.tests.adrevenue.\(UUID().uuidString)"
        storage = NativeStorage(service: suiteName, defaults: UserDefaults(suiteName: suiteName)!)
        NetworkMonitor.shared.initialize()
        for _ in 0..<100 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try XCTSkipUnless(NetworkMonitor.shared.isOnline(), "process() does not deliver offline")
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    private func makeQueue(maxItems: Int = 500) async -> (PendingRetry, Server) {
        let queue = PendingRetry(storage: storage, storageKey: key, maxItems: maxItems, maxAgeMs: 86_400_000)
        let server = Server()
        await queue.setPosterForTesting { _, body, _ in await server.answer(body) }
        return (queue, server)
    }

    private func put(_ queue: PendingRetry, _ text: String) async {
        await queue.enqueue(url: "/sdk/ingest/batch", body: Data(text.utf8), headers: [:])
    }

    func testAFailedSendStaysAndArrivesOnceAfterTheAppReopens() async {
        let (queue, server) = await makeQueue()
        await server.set(status: 503)
        await put(queue, "sum")
        await queue.process()
        await queue.process()
        let attempts = await server.received.count
        XCTAssertEqual(attempts, 1, "the backoff holds the second pass")

        let (reopened, healthy) = await makeQueue()
        await reopened.process()
        await reopened.process()
        let delivered = await healthy.received
        let left = await reopened.size()
        XCTAssertEqual(delivered, ["sum"])
        XCTAssertEqual(left, 0)
    }

    func testTheFirstFailedSendWaitsOneMinuteNotFive() async {
        let (queue, server) = await makeQueue()
        await server.set(status: 503)
        await put(queue, "sum")
        await queue.process()

        let item = await queue.snapshot()[0]
        let wait = item.nextAt - Date().timeIntervalSince1970 * 1000
        XCTAssertTrue((55_000...60_000).contains(wait), "waits \(wait) ms")
    }

    func testItNeverGivesUpByAttempts() async {
        for _ in 0..<4 {
            let (queue, server) = await makeQueue()
            if await queue.size() == 0 { await put(queue, "sum") }
            await server.set(status: 500)
            await queue.process()
        }
        let (queue, _) = await makeQueue()
        let items = await queue.snapshot()
        XCTAssertEqual(items.map(\.attempts), [4])
    }

    func testDropsAfter24Hours() async throws {
        let now = Date().timeIntervalSince1970 * 1000
        let stored = [23.0, 25.0].map { hours in
            PendingItem(id: "\(hours)", url: "/x", body: Data("\(hours)".utf8), headers: [:], attempts: 3,
                        nextAt: 0, createdAt: now - hours * 3_600_000)
        }
        storage.set(key, value: String(data: try JSONEncoder().encode(stored), encoding: .utf8)!)

        let (queue, server) = await makeQueue()
        await queue.process()

        let delivered = await server.received
        XCTAssertEqual(delivered, ["23.0"])
    }

    func testTheCapEvictsTheOldestAndNeverTouchesThePurchaseQueue() async {
        await PendingRetry.shared.clear()
        await PendingRetry.shared.save(url: "/x", body: Data("purchase".utf8), headers: [:])
        let (queue, _) = await makeQueue()
        for index in 0..<505 { await put(queue, "\(index)") }

        let items = await queue.snapshot()
        let purchases = await PendingRetry.shared.snapshot()
        XCTAssertEqual(items.count, 500)
        XCTAssertEqual(items.first.map { String(data: $0.body, encoding: .utf8) }, "5")
        XCTAssertEqual(purchases.map { String(data: $0.body, encoding: .utf8) }, ["purchase"])
        await PendingRetry.shared.clear()
    }

    func testAnItemThatArrivesDuringASlowSendGoesOutOnceRightAfter() async throws {
        let (queue, server) = await makeQueue()
        await server.set(delayMs: 200)
        await put(queue, "first")
        let running = Task { await queue.process() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await put(queue, "second")
        await queue.process()
        await running.value

        let delivered = await server.received
        let left = await queue.size()
        XCTAssertEqual(delivered, ["first", "second"])
        XCTAssertEqual(left, 0)
    }

    func testDisposeDuringASendDoesNotWipeWhatIsWaiting() async throws {
        let (queue, server) = await makeQueue()
        await server.set(delayMs: 200)
        await put(queue, "first")
        await put(queue, "second")
        let running = Task { await queue.process() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await server.set(status: 503)
        await queue.dispose()
        await running.value

        let (reopened, _) = await makeQueue()
        let left = await reopened.size()
        XCTAssertEqual(left, 2)
    }
}
