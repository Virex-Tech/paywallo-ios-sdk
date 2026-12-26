import XCTest
@testable import PaywalloSDK

/// An event that arrives while a send is in flight is neither dropped nor sent twice, on the
/// two paths purchases and regular events already use.
final class InFlightSendTests: XCTestCase {

    private actor Wire {
        private(set) var bodies: [String] = []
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
}
