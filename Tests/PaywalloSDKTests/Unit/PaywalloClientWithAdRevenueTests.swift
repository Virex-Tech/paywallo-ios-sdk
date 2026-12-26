import XCTest
@testable import PaywalloSDK

/// What `reset()`, `fullReset()` and `deleteUserData()` do with ad revenue that is still open or
/// waiting, through the public API. Nothing leaves the process: `LocalWire` answers. Runs after
/// `PaywalloClientTests` (XCTest goes by name), which need a client that was never initialized.
final class PaywalloClientWithAdRevenueTests: XCTestCase {

    private struct Event: Equatable {
        let user: String
        let micros: Int
    }

    private final class LocalWire: URLProtocol {
        private static let lock = NSLock()
        private static var status = 200
        private static var accepted: [String: Event] = [:]

        static func restart(status: Int) {
            lock.lock()
            defer { lock.unlock() }
            self.status = status
            accepted = [:]
        }
        static func events() -> [String: Event] {
            lock.lock()
            defer { lock.unlock() }
            return accepted
        }

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.1" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var chunk = [UInt8](repeating: 0, count: 4_096)
                while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 { body.append(contentsOf: chunk[..<count]) }
                stream.close()
            }
            Self.lock.lock()
            let status = Self.status
            if status == 200 { Self.accepted.merge(PaywalloClientWithAdRevenueTests.adRevenue(in: body)) { $1 } }
            Self.lock.unlock()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func adRevenue(in body: Data) -> [String: Event] {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let user = (json["context"] as? [String: Any])?["distinct_id"] as? String,
              let events = json["events"] as? [[String: Any]]
        else { return [:] }
        var found: [String: Event] = [:]
        for event in events where event["name"] as? String == "ad_revenue" {
            let payload = event["payload"] as? [String: Any]
            found[event["id"] as? String ?? "?"] = Event(user: user, micros: payload?["value_micros"] as? Int ?? -1)
        }
        return found
    }

    /// Everything stored on the disk or accepted by the server, each event once.
    private func owed() async -> [Event] {
        var events: [String: Event] = [:]
        for item in await PendingRetry.adRevenue.snapshot() { events.merge(Self.adRevenue(in: item.body)) { $1 } }
        events.merge(LocalWire.events()) { $1 }
        return events.values.sorted { $0.micros < $1.micros }
    }

    private func start(status: Int) async throws {
        LocalWire.restart(status: status)
        try await Paywallo.shared.initialize(PaywalloInitConfig(
            appKey: "pk_test", apiUrl: "http://127.0.0.1:9", autoStartSession: false, notifications: false, skan: false
        ))
    }

    override func setUp() async throws {
        await Paywallo.shared.fullReset()
        await Paywallo.shared.deleteUserData() // drops what another test left open in the shared client
        await PendingRetry.adRevenue.clear()
        URLProtocol.registerClass(LocalWire.self)
    }

    override func tearDown() async throws {
        await Paywallo.shared.fullReset()
        await PendingRetry.adRevenue.clear()
        await PendingRetry.shared.clear()
        URLProtocol.unregisterClass(LocalWire.self)
    }

    func testResetSendsTheOpenSumUnderTheIdentityThatIsLeaving() async throws {
        try await start(status: 200)
        let leaving = Paywallo.shared.getDistinctId()
        Paywallo.shared.trackAdRevenue(valueMicros: 10, currency: "USD")
        await Paywallo.shared.reset()
        let arriving = Paywallo.shared.getDistinctId()
        Paywallo.shared.trackAdRevenue(valueMicros: 20, currency: "USD")
        await Paywallo.shared.flushAdRevenue()

        let events = await owed()
        XCTAssertNotEqual(leaving, arriving)
        XCTAssertEqual(events, [Event(user: leaving, micros: 10), Event(user: arriving, micros: 20)])
    }

    func testFullResetStoresTheOpenSumBeforeTearingDown() async throws {
        try await start(status: 503)
        let leaving = Paywallo.shared.getDistinctId()
        Paywallo.shared.trackAdRevenue(valueMicros: 10, currency: "USD")
        await Paywallo.shared.fullReset()

        let events = await owed()
        XCTAssertEqual(events, [Event(user: leaving, micros: 10)])
    }

    func testDeleteUserDataErasesTheOpenSumAndTheStoredOne() async throws {
        try await start(status: 503)
        Paywallo.shared.trackAdRevenue(valueMicros: 10, currency: "USD")
        await Paywallo.shared.flushAdRevenue()
        let stored = await owed()
        XCTAssertEqual(stored.map(\.micros), [10])

        Paywallo.shared.trackAdRevenue(valueMicros: 20, currency: "USD")
        await Paywallo.shared.deleteUserData()
        LocalWire.restart(status: 200)
        await Paywallo.shared.flushAdRevenue()
        await PendingRetry.adRevenue.process()

        let left = await owed()
        XCTAssertEqual(left, [])
    }
}
