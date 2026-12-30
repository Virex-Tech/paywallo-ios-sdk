import XCTest
@testable import PaywalloSDK

/// Answers what `URLSession.shared` asks of `EraseServer.host`; the rest of the network is untouched.
private final class EraseServer: URLProtocol {
    static let host = "http://127.0.0.1:9"

    struct Request {
        let path: String
        let body: String
    }

    private static let lock = NSLock()
    private static var received: [Request] = []
    /// By path; 0 is a connection that fell and nil, for a path in here, an answer still to come.
    private static var statuses: [String: Int?] = [:]
    private static var unanswered: [EraseServer] = []

    private static func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    static func requests(_ path: String, with text: String = "") -> [Request] {
        locked { received.filter { $0.path == path && (text.isEmpty || $0.body.contains("\"\(text)\"")) } }
    }

    static func answer(_ path: String, _ status: Int?) {
        let released = locked { () -> [EraseServer] in
            statuses[path] = .some(status)
            guard status != nil else { return [] }
            defer { unanswered.removeAll { $0.request.url?.path == path } }
            return unanswered.filter { $0.request.url?.path == path }
        }
        released.forEach { $0.finish(status ?? 200) }
    }

    static func reset() {
        locked {
            received = []
            statuses = [:]
            unanswered = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.absoluteString.hasPrefix(host) == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body = request.httpBodyStream.map(Self.read) ?? ""
        let status = Self.locked { () -> Int? in
            Self.received.append(Request(path: path, body: body))
            let status = Self.statuses[path] ?? 200
            if status == nil { Self.unanswered.append(self) }
            return status
        }
        if let status = status { finish(status) }
    }

    override func stopLoading() {}

    private func finish(_ status: Int) {
        guard status > 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ stream: InputStream) -> String {
        stream.open()
        defer { stream.close() }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 { data.append(chunk, count: count) }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// `deleteUserData()` as the app calls it: public API on one side, what the server receives and
/// what stays on the disk on the other.
final class UserDataErasureTests: XCTestCase {

    /// Stops the pause between two attempts until the test opens it.
    private actor Gate {
        private(set) var waiting = 0
        private var open = false
        func wait() async {
            waiting += 1
            while !open { try? await Task.sleep(nanoseconds: 1_000_000) }
        }
        func release() { open = true }
    }

    private static let ingest = "/sdk/ingest/batch"
    private static let erase = "/sdk/identity/delete"

    private let client = PaywalloClient.shared
    private var realSleep: ((Int) async -> Void)!

    override func setUp() async throws {
        try await super.setUp()
        realSleep = RetryTiming.sleep
        RetryTiming.sleep = { _ in }
        URLProtocol.registerClass(EraseServer.self)
        EraseServer.reset()
        await client.fullReset()
        await emptyTheDisk()
        RetryCircuitBreaker.shared.reset()
        try await client.initialize(PaywalloInitConfig(
            appKey: "pk_test_erase", apiUrl: EraseServer.host, environment: .sandbox,
            autoStartSession: false, notifications: false, skan: false
        ))
    }

    override func tearDown() async throws {
        await client.fullReset()
        await emptyTheDisk()
        URLProtocol.unregisterClass(EraseServer.self)
        EraseServer.reset()
        RetryTiming.sleep = realSleep
        RetryCircuitBreaker.shared.reset()
        try await super.tearDown()
    }

    private func emptyTheDisk() async {
        for item in await PendingRetry.shared.snapshot() { await PendingRetry.shared.remove(item.id) }
    }

    private func sell(_ tx: String, priority: EventPriority = .critical) {
        client.track("transaction", properties: [
            "type": AnyCodable("completed"), "transaction_id": AnyCodable(tx), "product_id": AnyCodable("pro"),
            "amount": AnyCodable(19.9), "currency": AnyCodable("BRL"),
        ], priority: priority)
    }

    private func wait(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<5_000 {
            if await done() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    /// What the next launch of the app would find.
    private func disk(_ text: String) async -> [PendingItem] {
        await PendingRetry().snapshot().filter { String(data: $0.body, encoding: .utf8)?.contains("\"\(text)\"") == true }
    }

    func testTheSecondAttemptOfASaleDoesNotLeaveAfterTheErase() async throws {
        let gate = Gate()
        RetryTiming.sleep = { _ in await gate.wait() }
        EraseServer.answer(Self.ingest, 503)
        sell("tx_erased")
        let paused = await wait { await gate.waiting >= 1 && EraseServer.requests(Self.ingest, with: "tx_erased").count == 1 }
        XCTAssertTrue(paused)

        await client.deleteUserData()
        EraseServer.answer(Self.ingest, 200)
        await gate.release()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(EraseServer.requests(Self.ingest, with: "tx_erased").count, 1, "the second attempt left after the erase")
        let left = await disk("tx_erased")
        XCTAssertEqual(left, [])
    }

    /// Without a network the server has to learn it later, and not from the sales of that person.
    func testTheEraseRequestThatFoundNoNetworkStaysOnTheDisk() async {
        let person = client.getDistinctId()
        EraseServer.answer(Self.ingest, 0)
        EraseServer.answer(Self.erase, 0)
        sell("tx_erased")

        await client.deleteUserData()

        XCTAssertGreaterThanOrEqual(EraseServer.requests(Self.erase, with: person).count, 1)
        let waiting = await disk(person)
        XCTAssertEqual(waiting.map(\.url), [Self.erase])
        XCTAssertEqual(waiting.first?.attempts, 0)

        // The next person asks too, and the first request is still there.
        let next = client.getDistinctId()
        XCTAssertNotEqual(next, person)
        await client.deleteUserData()
        let first = await disk(person), second = await disk(next)
        XCTAssertEqual(first.map(\.url), [Self.erase])
        XCTAssertEqual(second.map(\.url), [Self.erase])
    }

    /// The server takes its time to answer the erase; meanwhile the next person buys.
    func testASaleOfTheNextPersonIsNotErasedWithTheFirst() async {
        let person = client.getDistinctId()
        EraseServer.answer(Self.erase, nil)
        EraseServer.answer(Self.ingest, 503)
        async let erased: Void = client.deleteUserData()
        let asked = await wait { !EraseServer.requests(Self.erase).isEmpty && self.client.getDistinctId() != person }
        XCTAssertTrue(asked, "still the person who asked to be erased")
        let next = client.getDistinctId()

        sell("tx_next")
        let failed = await wait { EraseServer.requests(Self.ingest, with: "tx_next").count == 2 }
        XCTAssertTrue(failed)
        EraseServer.answer(Self.erase, 200)
        await erased

        let queued = await disk("tx_next")
        XCTAssertEqual(queued.count, 1)
        let body = queued.first.flatMap { String(data: $0.body, encoding: .utf8) } ?? ""
        XCTAssertTrue(body.contains(next))
        XCTAssertFalse(body.contains(person))
    }

    /// `track()` without a priority waits up to 10 s for company, and would go out as the next person.
    func testASaleWaitingForTheBatchDoesNotLeave() async {
        sell("tx_erased", priority: .normal)
        await client.deleteUserData()
        for _ in 0..<PaywalloConstants.batchMaxSize { client.track("custom_after") }
        let flushed = await wait { !EraseServer.requests(Self.ingest, with: "custom_after").isEmpty }
        XCTAssertTrue(flushed)
        XCTAssertEqual(EraseServer.requests(Self.ingest, with: "tx_erased").count, 0)
    }

    /// Tracked on the line above the erase: it left as that person or it does not leave, and it never
    /// waits on the disk for the next launch.
    func testASaleTrackedRightBeforeTheEraseLeavesThenOrNever() async throws {
        EraseServer.answer(Self.ingest, 503)
        var buyers: [String: String] = [:]
        for number in 0..<30 {
            buyers["tx_\(number)"] = client.getDistinctId()
            sell("tx_\(number)")
            await client.deleteUserData()
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        for (tx, buyer) in buyers {
            for request in EraseServer.requests(Self.ingest, with: tx) { XCTAssertTrue(request.body.contains(buyer), tx) }
            let left = await disk(tx)
            XCTAssertEqual(left, [], tx)
        }
    }

    /// Kept as a dead letter it would hold on the device the id of the person who asked to be erased.
    func testARefusedEraseRequestLeavesNothingBehind() async {
        let person = client.getDistinctId()
        EraseServer.answer(Self.erase, 404)
        await client.deleteUserData()
        XCTAssertEqual(EraseServer.requests(Self.erase, with: person).count, 1)
        let left = await disk(person)
        XCTAssertEqual(left, [])
    }
}
