import XCTest
@testable import PaywalloSDK

/// An event that arrives while a send is in flight is neither dropped nor sent twice, on the
/// two paths purchases and regular events already use.
final class InFlightSendTests: XCTestCase {

    private actor Wire {
        private(set) var bodies: [String] = []
        private(set) var arrived = 0
        private var held = false
        func hold(_ held: Bool) { self.held = held }
        func arrive() async {
            arrived += 1
            while held { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        func record(_ body: Data) { bodies.append(String(data: body, encoding: .utf8) ?? "") }
        func count(of marker: String) -> Int { bodies.reduce(0) { $0 + $1.components(separatedBy: marker).count - 1 } }
    }

    func testCriticalEventArrivingDuringASlowSendGoesOutOnce() async throws {
        await PendingRetry.shared.clear()
        let wire = Wire()
        let deps = QueueDeps(
            getAppKey: { "pk_test" },
            isDebug: { false },
            post: { _, body, _ in
                try await Task.sleep(nanoseconds: 200_000_000)
                await wire.record(body)
                return HttpResponse<Data>(ok: true, status: 200, data: Data(), headers: [:])
            }
        )

        async let first: Void = postWithQueue(deps: deps, url: "/x", payload: Data("purchase_one".utf8), label: "a", priority: .critical)
        try await Task.sleep(nanoseconds: 50_000_000)
        async let second: Void = postWithQueue(deps: deps, url: "/x", payload: Data("purchase_two".utf8), label: "b", priority: .critical)
        _ = await (first, second)

        let one = await wire.count(of: "purchase_one")
        let two = await wire.count(of: "purchase_two")
        let left = await PendingRetry.shared.size()
        XCTAssertEqual([one, two, left], [1, 1, 0])
    }

    func testRegularEventArrivingDuringASlowBatchGoesInTheNextOne() async throws {
        let wire = Wire()
        let batcher = EventBatcher()
        batcher.initialize(
            post: { _, body, _, _ in
                try? await Task.sleep(nanoseconds: 200_000_000)
                await wire.record(body)
            },
            contextProvider: { IngestContext() }
        )
        await batcher.track(name: "early_event", properties: [:])

        let slow = Task { await batcher.flush() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await batcher.track(name: "late_event", properties: [:])
        await slow.value
        await batcher.flush()

        let early = await wire.count(of: "early_event")
        let late = await wire.count(of: "late_event")
        XCTAssertEqual([early, late], [1, 1])
    }

    // MARK: - `fullReset()` while a purchase is being sent

    private static let queueKey = "@paywallo:pending_retry_test"

    /// Two purchases on disk, both due, and an app that calls `fullReset()` (`dispose()`) while
    /// the first is on its way. Returns what a new launch finds and what it sends.
    private func fullResetDuringAPurchaseSend(
        answer: Int, reopenAtOnce: Bool = false
    ) async throws -> (sent: [String], left: [PendingItem]) {
        NetworkMonitor.shared.initialize()
        for _ in 0..<100 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try XCTSkipUnless(NetworkMonitor.shared.isOnline(), "process() does not deliver offline")

        let suite = "com.paywallo.sdk.tests.inflight.\(UUID().uuidString)"
        let storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let wire = Wire()
        let queue = PendingRetry(storage: storage, storageKey: Self.queueKey)
        await wire.hold(true)
        await queue.setPosterForTesting { _, body, _ in
            await wire.arrive()
            await wire.record(body)
            return (ok: answer == 200, status: answer)
        }
        for name in ["purchase_one", "purchase_two"] {
            await queue.enqueue(url: "/x", body: Data(name.utf8), headers: [:])
        }
        let running = Task { await queue.process() }
        for _ in 0..<3_000 where await wire.arrived == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        await queue.dispose()
        if reopenAtOnce {
            await queue.setPosterForTesting { _, body, _ in
                await wire.record(body)
                return (ok: true, status: 200)
            }
            await queue.process()
        }
        await wire.hold(false)
        await running.value

        let reopened = PendingRetry(storage: storage, storageKey: Self.queueKey)
        return (await wire.bodies, await reopened.snapshot())
    }

    func testFullResetDuringAPurchaseSendThatSucceedsKeepsTheOneThatWaits() async throws {
        let (sent, left) = try await fullResetDuringAPurchaseSend(answer: 200)
        XCTAssertEqual(sent, ["purchase_one"])
        XCTAssertEqual(left.map { String(data: $0.body, encoding: .utf8) }, ["purchase_two"])
        XCTAssertEqual(left.map(\.deadLetter), [nil])
    }

    func testFullResetDuringARefusedPurchaseSendKeepsBothAndMarksTheRefused() async throws {
        let (sent, left) = try await fullResetDuringAPurchaseSend(answer: 400)
        XCTAssertEqual(sent, ["purchase_one"])
        XCTAssertEqual(left.map { String(data: $0.body, encoding: .utf8) }, ["purchase_one", "purchase_two"])
        XCTAssertEqual(left.map(\.deadLetter), [true, nil])
    }

    func testFullResetAndInitializeDuringAPurchaseSendDeliversEachOnce() async throws {
        let (sent, left) = try await fullResetDuringAPurchaseSend(answer: 200, reopenAtOnce: true)
        XCTAssertEqual(sent, ["purchase_one", "purchase_two"])
        XCTAssertEqual(left.count, 0)
    }

    /// The retry policy of a purchase is the one of 2.11.1: 1 min, then 5 min, then it leaves.
    func testAPurchaseStillLeavesAfterTwoFailedRetries() async throws {
        let suite = "com.paywallo.sdk.tests.inflight.\(UUID().uuidString)"
        let storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        NetworkMonitor.shared.initialize()
        for _ in 0..<100 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try XCTSkipUnless(NetworkMonitor.shared.isOnline(), "process() does not deliver offline")

        func open() async -> PendingRetry {
            let queue = PendingRetry(storage: storage, storageKey: Self.queueKey)
            await queue.setPosterForTesting { _, _, _ in (ok: false, status: 503) }
            return queue
        }
        /// Minutes until the next attempt; then the clock is moved past it.
        func waitThenMakeDue() async throws -> Double? {
            guard var item = await open().snapshot().first else { return nil }
            let minutes = (item.nextAt - Date().timeIntervalSince1970 * 1000) / 60_000
            item.nextAt = 0
            storage.set(Self.queueKey, value: String(data: try JSONEncoder().encode([item]), encoding: .utf8)!)
            return minutes.rounded()
        }

        await open().save(url: "/x", body: Data("purchase".utf8), headers: [:])
        var waits = [try await waitThenMakeDue()]
        await open().process()
        waits.append(try await waitThenMakeDue())
        await open().process()
        waits.append(try await waitThenMakeDue())
        XCTAssertEqual(waits, [1, 5, nil])
    }
}
