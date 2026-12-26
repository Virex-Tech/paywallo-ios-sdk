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

    /// Waits for the event instead of a fixed time: a busy Mac can stop a test for seconds.
    private func wait(for count: Int, in sent: Sent) async throws {
        for _ in 0..<3_000 where await sent.totals.count < count { try await pause(10) }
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
        try await wait(for: 1, in: sent)

        let totals = await sent.totals
        XCTAssertEqual(totals, [total(3, "USD", "admob", "banner", 2)])
    }

    func testLeavingTheScreenSendsAtOnce() async throws {
        let center = NotificationCenter()
        let (aggregator, sent) = makeAggregator(center: center)
        aggregator.add(valueMicros: 1, currency: "USD", network: "admob", format: "banner")
        center.post(name: leaving, object: nil)
        try await wait(for: 1, in: sent)
        aggregator.add(valueMicros: 2, currency: "USD", network: "admob", format: "banner")
        try await wait(for: 2, in: sent)
        center.post(name: returning, object: nil)
        aggregator.add(valueMicros: 4, currency: "USD", network: "admob", format: "banner")
        try await pause(200)

        let totals = await sent.totals
        XCTAssertEqual(totals.map(\.valueMicros), [1, 2])
    }

    /// `reset()` flushes and then changes the identity: a sum the window already took must be
    /// stored before that.
    func testFlushWaitsForTheSumTheWindowIsStoring() async throws {
        let (aggregator, _) = makeAggregator(windowMs: 50)
        var user = "leaving"
        var storing = false
        var stored: [String] = []
        aggregator.send = { _ in
            storing = true
            try? await Task.sleep(nanoseconds: 200_000_000)
            stored.append(user)
        }
        aggregator.add(valueMicros: 1, currency: "USD", network: "admob", format: "banner")
        for _ in 0..<3_000 where !storing { try await pause(10) }
        await aggregator.flush()
        user = "arriving"
        for _ in 0..<3_000 where stored.isEmpty { try await pause(10) }

        XCTAssertEqual(stored, ["leaving"])
    }

    func testDiscardDropsTheOpenSumAndWaitsForTheOneBeingStored() async {
        let (aggregator, _) = makeAggregator()
        var storing = false
        var stored: [Int] = []
        aggregator.send = { total in
            storing = true
            try? await Task.sleep(nanoseconds: 100_000_000)
            stored.append(total.valueMicros)
        }
        aggregator.add(valueMicros: 1, currency: "USD", network: "admob", format: "banner")
        let flushing = Task { await aggregator.flush() }
        for _ in 0..<3_000 where !storing { try? await pause(10) }
        aggregator.add(valueMicros: 2, currency: "USD", network: "admob", format: "banner")
        await aggregator.discard()?.value
        XCTAssertEqual(stored, [1])

        await flushing.value
        await aggregator.flush()
        XCTAssertEqual(stored, [1])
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
        try await wait(for: 1, in: sent)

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
        var held = false
        private(set) var arrived = 0
        private(set) var received: [String] = []
        func set(status: Int) { self.status = status }
        func set(delayMs: UInt64) { self.delayMs = delayMs }
        func set(held: Bool) { self.held = held }
        /// Returns with a send on its way, which stays there until `set(held: false)`.
        func waitForASend() async throws {
            for _ in 0..<3_000 where arrived == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        func answer(_ body: Data) async -> (ok: Bool, status: Int) {
            arrived += 1
            while held { try? await Task.sleep(nanoseconds: 5_000_000) }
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

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ step: String) { lock.lock(); list.append(step); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
        func count(_ step: String) -> Int { all.filter { $0 == step }.count }
    }

    /// History 12 of the draw with seed 192, in the order that lost it: off screen, the SDK
    /// becomes ready between the impression and the notice of that impression being handled.
    /// An app killed right after `flush()` returns must find the whole sum on disk.
    func testHistory12TheWholeSumIsOnDiskWhenFlushReturns() async throws {
        let (queue, _) = await makeQueue()
        let center = NotificationCenter()
        let leaving = Notification.Name("test.leaving")
        let aggregator = AdRevenueAggregator(
            center: center,
            appState: AppStateNotifications(leaving: [leaving], returning: Notification.Name("test.returning"))
        )
        let steps = Steps()
        aggregator.canSend = {
            steps.add("asked")
            usleep(100_000)
            return steps.count("SDK ready") == 1
        }
        aggregator.send = { total in
            steps.add("took \(total.valueMicros)")
            try? await Task.sleep(nanoseconds: 50_000_000)
            await queue.enqueue(url: "/x", body: Data("\(total.valueMicros)".utf8), headers: [:])
            steps.add("stored \(total.valueMicros)")
        }

        center.post(name: leaving, object: nil)
        for _ in 0..<500 where steps.count("asked") < 1 { try await Task.sleep(nanoseconds: 1_000_000) }
        aggregator.add(valueMicros: 150_000_000, currency: "BRL", network: "admob", format: "banner")
        for _ in 0..<500 where steps.count("asked") < 2 { try await Task.sleep(nanoseconds: 1_000_000) }
        steps.add("SDK ready")
        aggregator.resume()
        await aggregator.flush()
        steps.add("flush returned")

        let (reopened, _) = await makeQueue()
        let onDisk = await reopened.snapshot().map { String(data: $0.body, encoding: .utf8) }
        XCTAssertEqual(onDisk, ["100000000", "50000000"])
        XCTAssertEqual(steps.all.filter { $0 != "asked" },
                       ["SDK ready", "took 100000000", "stored 100000000", "took 50000000", "stored 50000000", "flush returned"])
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

    func testDisposeDuringASendThatSucceedsKeepsWhatIsWaiting() async throws {
        let (queue, server) = await makeQueue()
        await server.set(held: true)
        await put(queue, "first")
        await put(queue, "second")
        let running = Task { await queue.process() }
        try await server.waitForASend()
        await queue.dispose()
        await server.set(held: false)
        await running.value

        let (reopened, healthy) = await makeQueue()
        await reopened.process()
        let before = await server.received
        let after = await healthy.received
        XCTAssertEqual(before, ["first"])
        XCTAssertEqual(after, ["second"])
    }

    /// `deleteUserData()`: what already left may arrive, the rest is never sent.
    func testClearDuringASendStopsTheRest() async throws {
        let (queue, server) = await makeQueue()
        await server.set(held: true)
        for text in ["first", "second", "third"] { await put(queue, text) }
        let running = Task { await queue.process() }
        try await server.waitForASend()
        await queue.clear()
        await server.set(held: false)
        await running.value

        let delivered = await server.received
        let (reopened, _) = await makeQueue()
        let left = await reopened.size()
        XCTAssertEqual(delivered, ["first"])
        XCTAssertEqual(left, 0)
    }
}
