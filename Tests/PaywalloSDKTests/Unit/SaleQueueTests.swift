import XCTest
@testable import PaywalloSDK

/// What a paid purchase can count on, one rule at a time. Only names that 2.11.2 also has are used
/// here, so the same file shows what was lost there: time passes by writing the disk and opening again.
final class SaleQueueTests: XCTestCase {

    private actor Server {
        private(set) var bodies: [Data] = []
        private var statuses: [String: Int] = [:]
        private var status = 200
        func answer(_ status: Int, to transaction: String? = nil) {
            if let transaction = transaction { statuses[transaction] = status } else { self.status = status }
        }
        func post(_ body: Data) -> Int {
            bodies.append(body)
            return statuses[Sent(body).tx] ?? status
        }
        var sent: [Sent] { bodies.map(Sent.init) }
    }

    /// The event of a request, read without the SDK.
    private struct Sent: Equatable {
        let id: String, tx: String, line: String, ts: Double
        init(_ body: Data) {
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let event = (json["events"] as? [[String: Any]])?.first ?? [:]
            let payload = event["payload"] as? [String: Any] ?? [:]
            func text(_ value: Any?) -> String { value.map { "\($0)" } ?? "-" }
            id = text(event["id"])
            ts = (event["ts"] as? NSNumber)?.doubleValue ?? 0
            tx = text(payload["tx_id"] ?? payload["transaction_id"])
            line = [tx, text(payload["type"]), text(payload["product_id"]), text(payload["amount"]), text(payload["currency"]),
                    text((json["context"] as? [String: Any])?["distinct_id"])].joined(separator: " ")
        }
    }

    private let server = Server()
    private var suite = ""
    private var defaults: UserDefaults!
    private let key = "fila"

    override func setUp() async throws {
        suite = "com.paywallo.sdk.tests.sale.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        NetworkMonitor.shared.initialize()
        for _ in 0..<60 where NetworkMonitor.shared.forceCheck() != .online { try await Task.sleep(nanoseconds: 50_000_000) }
        guard NetworkMonitor.shared.isOnline() else { throw XCTSkip("sem rede no Mac: process() não entrega offline por design") }
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        await PendingRetry.shared.clear()
    }

    // MARK: - The disk

    private static func body(_ tx: String, type: String = "completed", name: String = "transaction", amount: Double? = 19.9) -> Data {
        var payload: [String: Any] = ["type": type, "tx_id": tx, "product_id": "mensal", "currency": "BRL"]
        payload["amount"] = amount
        let event: [String: Any] = ["id": "event-\(tx)", "ts": 1_700_000_000_000, "name": name, "payload": payload]
        return try! JSONSerialization.data(withJSONObject: ["context": ["distinct_id": "A"], "events": [event]] as [String: Any], options: .sortedKeys)
    }

    private func item(_ id: String, _ body: Data, url: String = "/sdk/ingest/batch", nextAt: Double = 0, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "url": url, "body": body.base64EncodedString(), "headers": ["X-App-Key": "pk_test"], "attempts": 0, "nextAt": nextAt]
            .merging(more) { $1 }
    }

    private func write(_ items: [Any]) {
        defaults.set(String(data: try! JSONSerialization.data(withJSONObject: items), encoding: .utf8)!, forKey: key)
    }

    private func disk() -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: Data((defaults.string(forKey: key) ?? "[]").utf8)) as? [[String: Any]]) ?? []
    }

    private func onDisk() -> [String] { disk().map { $0["id"] as? String ?? "?" } }

    /// The app opens with what is on the disk, every wait over, and sends what is due.
    @discardableResult
    private func open(waitsOver: Bool = true) async -> PendingRetry {
        if waitsOver, !disk().isEmpty { write(disk().map { $0["url"] as? String == "/sdk/purchases/validate" ? $0 : $0.merging(["nextAt": 0]) { $1 } }) }
        let queue = PendingRetry(storage: NativeStorage(service: suite, defaults: defaults), storageKey: key)
        let server = self.server
        await queue.setPosterForTesting { _, body, _ in
            let status = await server.post(body)
            return (ok: status == 200, status: status)
        }
        await queue.process()
        return queue
    }

    // MARK: - Until it is accepted

    func testASaleIsSentUntilTheServerAcceptsIt_andAnythingElseStillHasTwoRetries() async {
        write([item("venda", Self.body("1")), item("install", Self.body("2", name: "lifecycle")), item("reembolso", Self.body("3", type: "refunded"))])
        for status in [503, 0, 429, 500, 503, 502, 504, 503, 503, 503, 503, 503] {
            await server.answer(status)
            await open()
        }
        XCTAssertEqual(onDisk(), ["venda"])

        await server.answer(200)
        await open()
        XCTAssertEqual(onDisk(), [])
        let sent = await server.bodies
        XCTAssertEqual(Set(sent.filter { Sent($0).tx == "1" }), [Self.body("1")], "every attempt is the same request")
        XCTAssertEqual(sent.filter { Sent($0).tx == "1" }.count, 13)
        XCTAssertEqual(sent.filter { Sent($0).tx == "2" }.count, 2)
        XCTAssertEqual(sent.filter { Sent($0).tx == "3" }.count, 2)
    }

    func testASaleAnsweredWithAnother4xxIsTriedAgain() async {
        for status in [401, 403, 404, 408, 413] {
            write([item("venda", Self.body("\(status)")), item("identify", Data("{}".utf8), url: "/sdk/identity/identify")])
            await server.answer(status)
            await open()
            await server.answer(200)
            await open()
            XCTAssertEqual(onDisk(), ["identify"], "status \(status)")
            let sent = await server.sent
            XCTAssertEqual(sent.filter { $0.tx == "\(status)" }.count, 2, "status \(status)")
        }
    }

    /// The first send, which is not of the queue, follows the same rule.
    func testTheFirstSendOfASaleAnsweredWith404IsKeptForAnotherTry() async {
        for (status, body, isDead) in [(404, Self.body("1"), false), (404, Self.body("2", name: "lifecycle"), true), (400, Self.body("3"), true)] {
            await PendingRetry.shared.clear()
            let deps = QueueDeps(getAppKey: { "pk_test" }, isDebug: { false }, post: { _, _, _ in
                HttpResponse<Data>(ok: false, status: status, data: Data(), headers: [:])
            })
            await postWithQueue(deps: deps, url: "/sdk/ingest/batch", payload: body, label: "evento", priority: .critical)
            let left = await PendingRetry.shared.snapshot()
            XCTAssertEqual(left.map(\.body), [body])
            XCTAssertEqual(left.first?.deadLetter ?? false, isDead, "\(status) \(Sent(body).line)")
        }
    }

    func testARefusedSaleStaysOnDiskWithItsStatus_andTheNextOneLeaves() async {
        for status in [400, 422] {
            write([item("recusada", Self.body("1")), item("boa", Self.body("2"))])
            await server.answer(status, to: "1")
            let before = await server.sent.count
            for _ in 0..<3 { await open() }
            XCTAssertEqual(onDisk(), ["recusada"])
            XCTAssertEqual(disk().first?["refusedStatus"] as? Int, status)
            let sent = await server.sent[before...].map(\.tx)
            XCTAssertEqual(sent, ["1", "2"])
        }
    }

    /// The clock went back a year with the sale waiting: it does not wait for the year to pass.
    func testASaleIsSentWhenTheClockOfTheDeviceGoesBack() async {
        let nextYear = Date().timeIntervalSince1970 * 1_000 + 365 * 86_400_000
        write([item("venda", Self.body("1"), nextAt: nextYear), item("evento", Self.body("2", name: "lifecycle"), nextAt: nextYear)])
        await open(waitsOver: false)
        XCTAssertEqual(onDisk(), ["evento"])
    }

    // MARK: - The 50 places

    private func full(_ count: Int, _ more: [String: Any] = [:], of make: (Int) -> Data) -> [[String: Any]] {
        (0..<count).map { item("\($0)", make($0), nextAt: Date().timeIntervalSince1970 * 1_000 + 60_000, more) }
    }

    func testTheSaleIsTheLastToLeaveAFullQueue() async {
        let common = Self.body("novo", name: "lifecycle"), sale = Self.body("nova")
        func after(_ items: [[String: Any]], _ body: Data) async -> [String] {
            write(items)
            let queue = await open(waitsOver: false)
            _ = await queue.reserve(url: "/sdk/ingest/batch", body: body, headers: [:])
            return disk().map { Sent(Data(base64Encoded: $0["body"] as! String)!).tx }
        }

        // 49 events and, older than all of them, one sale.
        let oldSale = [item("venda", Self.body("venda"), nextAt: Date().timeIntervalSince1970 * 1_000 + 60_000)]
        var left = await after(oldSale + full(49) { Self.body("e\($0)", name: "lifecycle") }, common)
        XCTAssertEqual(left, ["venda"] + (1..<49).map { "e\($0)" } + ["novo"])

        // Only sales: an event does not take the place of one, a sale takes the place of the oldest.
        let sales = full(50) { Self.body("v\($0)") }
        left = await after(sales, common)
        XCTAssertEqual(left, (0..<50).map { "v\($0)" })
        left = await after(sales, sale)
        XCTAssertEqual(left, (1..<50).map { "v\($0)" } + ["nova"])

        // What was refused takes no place, and has 50 of its own.
        left = await after(full(50, ["deadLetter": true, "refusedStatus": 400]) { Self.body("r\($0)") }, sale)
        XCTAssertEqual(left, (0..<50).map { "r\($0)" } + ["nova"])
    }

    /// Everything in flight: the events leave before the sale, which is the oldest.
    func testASaleInFlightOutlivesTheEventsInFlight() async {
        write([])
        let queue = await open()
        _ = await queue.reserve(url: "/sdk/ingest/batch", body: Self.body("venda"), headers: [:])
        for n in 0..<50 { _ = await queue.reserve(url: "/sdk/ingest/batch", body: Self.body("e\(n)", name: "lifecycle"), headers: [:]) }
        let left = disk().map { Sent(Data(base64Encoded: $0["body"] as! String)!).tx }
        XCTAssertEqual(left.first, "venda")
        XCTAssertEqual(left.count, 50)
    }

    // MARK: - The disk of 2.11.2

    private func receipt(_ fields: [String: Any]) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: fields).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJFUzI1NiJ9.\(payload).c2ln"
    }

    /// The body `IAPService` of 2.11.2 wrote, in `purchase()` and in `restore()`.
    private func validation(_ tx: String, _ product: String, price: Double, _ currency: String, receipt: [String: Any], person: String = "A") -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "platform": "ios", "receipt_data": self.receipt(receipt), "product_id": product, "transaction_id": tx,
            "price_local": price, "currency": currency, "country": "BR", "distinct_id": person, "paywall_placement": "inicio",
        ] as [String: Any])
    }

    func testWhatOlderVersionsLeftArrivesOnce_withPersonPriceAndDay() async {
        let yesterday = 1_798_600_000_000.0, lastYear = 1_767_000_000_000.0
        let dead: [String: Any] = ["deadLetter": true]
        // 2.11.2 waited one minute after the last of its four requests.
        func asked(_ id: String, _ body: Data, _ more: [String: Any] = [:]) -> [String: Any] {
            item(id, body, url: "/sdk/purchases/validate", nextAt: yesterday + 130_000, more)
        }
        func items() -> [Any] {
            [
                // Alive, with the price as 2.11.2 wrote it.
                asked("viva", validation("2000000000000001", "mensal", price: 59.989999999999995, "USD", receipt: ["purchaseDate": yesterday])),
                // Answered with the 404 of the route that is gone.
                asked("morta", validation("2000000000000002", "anual", price: 299, "BRL", receipt: ["purchaseDate": yesterday, "price": 299_000, "currency": "BRL"], person: "B"), dead),
                // `restore()`, with and without the product loaded: a purchase of long ago, maybe counted.
                asked("restore", validation("2000000000000003", "semanal", price: 4.5, "EUR", receipt: ["purchaseDate": lastYear, "price": 4_500, "currency": "EUR"]), dead),
                asked("restore2", validation("2000000000000008", "semanal", price: 0, "USD", receipt: ["purchaseDate": lastYear, "price": 4_500, "currency": "EUR"])),
                asked("teste", validation("2000000000000004", "anual", price: 299, "BRL", receipt: ["purchaseDate": yesterday, "price": 0, "currency": "BRL", "offerDiscountType": "FREE_TRIAL"])),
                // The same purchase twice: once as a sale that is waiting, once as two validations.
                item("venda", Self.body("2000000000000005")),
                asked("repetida", validation("2000000000000005", "mensal", price: 19.9, "BRL", receipt: ["purchaseDate": yesterday])),
                asked("repetida2", validation("2000000000000002", "anual", price: 299, "BRL", receipt: ["purchaseDate": yesterday])),
                // Given up on by the old rule, for any 4xx.
                item("desistida", Self.body("6"), dead),
                // Nobody knows what was paid.
                asked("sem preço", validation("2000000000000007", "mensal", price: 0, "USD", receipt: ["purchaseDate": yesterday])),
                ["id": "corrompido", "body": 7] as [String: Any],
            ]
        }
        // Opened and closed before any answer, as many times as it takes, it is the same thing.
        for openings in [1, 3] {
            write(items())
            let before = await server.sent.count
            await server.answer(503)
            for _ in 1..<openings { await open() }
            await server.answer(200)
            await open()
            await open()

            let sent = await server.sent[before...]
            var accepted: [String] = [], days: [String: Double] = [:]
            for one in sent where !accepted.contains(one.line) { accepted.append(one.line); days[one.tx] = one.ts }
            XCTAssertEqual(accepted.sorted(), [
                "2000000000000001 completed mensal 59.99 USD A", "2000000000000002 completed anual 299 BRL B",
                "2000000000000004 trial_started anual 0 BRL A",
                "2000000000000005 completed mensal 19.9 BRL A", "6 completed mensal 19.9 BRL A",
            ])
            XCTAssertEqual(sent.count, 5 * openings)
            XCTAssertEqual(Set(sent.map { "\($0.tx) \($0.id)" }).count, 5, "one event id for each, in every attempt")
            XCTAssertEqual(days["2000000000000001"], yesterday)
            XCTAssertEqual(onDisk(), ["restore", "restore2", "sem preço"])
        }
    }

    // MARK: - Whose purchase it is

    private func batcher(_ person: @escaping () -> String) -> EventBatcher {
        let batcher = EventBatcher(), server = self.server
        batcher.initialize(post: { _, body, _, _ in _ = await server.post(body) }, contextProvider: {
            var context = IngestContext()
            context.distinctId = person()
            return context
        }, distinctIdProvider: person)
        return batcher
    }

    private func arrived(_ count: Int) async -> [Sent] {
        for _ in 0..<2_000 where await server.bodies.count < count { try? await Task.sleep(nanoseconds: 1_000_000) }
        return await server.sent
    }

    private static func sale(_ tx: String) -> [String: AnyCodable] {
        ["type": AnyCodable("completed"), "transaction_id": AnyCodable(tx), "product_id": AnyCodable("mensal"), "amount": AnyCodable(19.9), "currency": AnyCodable("BRL")]
    }

    func testASaleLeavesUnderTheNameOfWhoBought() async {
        var person = "A"
        let batcher = batcher { person }
        batcher.enqueue(name: "transaction", properties: Self.sale("1"), priority: .critical)
        person = "B"
        batcher.enqueue(name: "transaction", properties: Self.sale("2"), priority: .critical)
        person = "C"
        let sent = await arrived(2)
        XCTAssertEqual(sent.map(\.line).sorted(), ["1 completed mensal 19.9 BRL A", "2 completed mensal 19.9 BRL B"])
    }

    /// The app tracked the sale without saying the priority: it does not wait for the batch in memory.
    func testASaleTrackedWithoutPriorityIsCritical() async {
        let batcher = EventBatcher(), server = self.server
        batcher.initialize(post: { _, body, _, priority in if priority == .critical { _ = await server.post(body) } }, contextProvider: { IngestContext() })
        batcher.enqueue(name: "transaction", properties: Self.sale("1"), priority: .normal)
        batcher.enqueue(name: "transaction", properties: ["type": AnyCodable("refunded"), "tx_id": AnyCodable("2")], priority: .normal)
        let sent = await arrived(1)
        XCTAssertEqual(sent.map(\.tx), ["1"])
    }

    /// Before the start: the first 50 that wait are sales, and no event takes the place of one.
    func testTheSaleIsTheLastToLeaveTheWaitForTheStart() async {
        let batcher = EventBatcher(), server = self.server
        batcher.enqueue(name: "transaction", properties: Self.sale("0"), priority: .critical)
        for n in 0..<60 { batcher.enqueue(name: "lifecycle", properties: ["type": AnyCodable("e\(n)")], priority: .critical) }
        for n in 1..<50 { batcher.enqueue(name: "transaction", properties: Self.sale("\(n)"), priority: .critical) }
        batcher.enqueue(name: "lifecycle", properties: ["type": AnyCodable("depois")], priority: .critical)
        batcher.initialize(post: { _, body, _, _ in _ = await server.post(body) }, contextProvider: { IngestContext() }, distinctIdProvider: { "A" })
        let sent = await arrived(50)
        XCTAssertEqual(Set(sent.map(\.tx)), Set((0..<50).map(String.init)))
        XCTAssertEqual(Set(sent.map { $0.line.suffix(1) }), ["A"])
    }
}
