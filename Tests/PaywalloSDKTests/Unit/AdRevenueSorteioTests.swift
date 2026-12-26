import XCTest
@testable import PaywalloSDK

/// 500 histories with a fixed seed through the real aggregator, batcher and durable queue,
/// with a fake server. A slow, obvious ledger written apart says what must arrive.
/// Never: revenue lost, sent twice, invented, or an event above the server cap.
final class AdRevenueSorteioTests: XCTestCase {

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private actor Server {
        var status = 200
        var delayNs: UInt64 = 0
        private(set) var accepted: [Data] = []
        func set(status: Int) { self.status = status }
        func set(delayNs: UInt64) { self.delayNs = delayNs }
        func answer(_ body: Data) async -> (ok: Bool, status: Int) {
            let now = status
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            if now == 200 { accepted.append(body) }
            return (ok: now == 200, status: now)
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func set(_ new: Int) { lock.lock(); value = new; lock.unlock() }
        func add() { lock.lock(); value += 1; lock.unlock() }
        func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: - The slow ledger

    private struct Impression { let key: String; let micros: Int }
    private struct Expected { let line: String; var due: Bool }

    private struct Ledger {
        var open: [Impression] = []
        var waiting: [Expected] = []
        var delivered: [String] = []
        var created = 0

        mutating func close() {
            var keys: [String] = []
            for impression in open where !keys.contains(impression.key) { keys.append(impression.key) }
            for key in keys {
                var sum = 0, count = 0
                for impression in open where impression.key == key { sum += impression.micros; count += 1 }
                var chunks: [Int] = []
                while sum > 100_000_000 { chunks.append(100_000_000); sum -= 100_000_000 }
                chunks.append(sum)
                for (index, chunk) in chunks.enumerated() {
                    waiting.append(Expected(line: "\(key)|\(chunk)|\(index == 0 ? count : 1)", due: true))
                    created += 1
                }
            }
            open = []
        }

        mutating func attempt(status: Int) {
            var rest: [Expected] = []
            for var event in waiting {
                if !event.due { rest.append(event) }
                else if status == 200 { delivered.append(event.line) }
                else if status != 400 { event.due = false; rest.append(event) }
            }
            waiting = rest
        }

        mutating func reopen() {
            for index in waiting.indices { waiting[index].due = true }
        }
    }

    // MARK: - The real program

    private final class App {
        let center = NotificationCenter()
        let aggregator: AdRevenueAggregator
        let queue: PendingRetry
        let batcher = EventBatcher()
        let ready: Flag
        let stored = Flag()

        init(storage: NativeStorage, key: String, server: Server, ready: Flag) async {
            self.ready = ready
            aggregator = AdRevenueAggregator(
                center: center,
                appState: AppStateNotifications(leaving: [Notification.Name("leave")], returning: Notification.Name("return"))
            )
            queue = PendingRetry(storage: storage, storageKey: key, maxItems: 500, maxAgeMs: 86_400_000)
            await queue.setPosterForTesting { _, body, _ in await server.answer(body) }
            let queue = self.queue, stored = self.stored
            batcher.initialize(
                post: { _, _, _, _ in },
                contextProvider: { IngestContext() },
                store: { url, body in
                    await queue.enqueue(url: url, body: body, headers: [:])
                    await queue.process()
                    stored.add()
                }
            )
            let batcher = self.batcher
            aggregator.canSend = { ready.get() == 1 }
            aggregator.send = { await batcher.track(name: "ad_revenue", properties: $0.properties) }
        }
    }

    private enum Action: CaseIterable {
        case ad, ad2, ad3, invalid, huge, flush, leave, comeBack, kill, down503, offline, refuse400, up,
             becomeReady, loseReady, slowSend, dayLater
    }

    func testFiveHundredHistories() async throws {
        NetworkMonitor.shared.initialize()
        for _ in 0..<100 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try XCTSkipUnless(NetworkMonitor.shared.isOnline(), "process() does not deliver offline")

        let suite = "com.paywallo.sdk.tests.sorteio.\(UUID().uuidString)"
        let storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var random = SplitMix(state: 192)
        var appeared: [String: Int] = [:]
        var wrong: [String: Int] = [:]
        var failures = 0

        for story in 0..<500 {
            let key = "q\(story)"
            let server = Server()
            let ready = Flag()
            ready.set(1)
            var app = await App(storage: storage, key: key, server: server, ready: ready)
            var ledger = Ledger()
            var status = 200
            var offScreen = false
            var seen: Set<String> = []
            var trace: [String] = []

            // Off screen the flush runs in its own task: wait for it to reach the disk.
            func settle(_ before: Int) async throws {
                let expected = ledger.created - before
                for _ in 0..<2_000 where app.stored.get() < expected {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }

            func ad(_ micros: Int, _ currency: String, _ network: String, _ format: String) async throws {
                let code = currency.uppercased()
                let valid = micros >= 0 && code.count == 3
                if valid { ledger.open.append(Impression(key: "\(code)|\(network)|\(format)", micros: micros)) }
                let before = ledger.created
                app.stored.set(0)
                let goesNow = valid && offScreen && ready.get() == 1
                if goesNow { ledger.close() }
                app.aggregator.add(valueMicros: micros, currency: currency, network: network, format: format)
                if goesNow {
                    try await settle(before)
                    ledger.attempt(status: status)
                }
            }

            func flush() async {
                if ready.get() == 1 {
                    let had = !ledger.open.isEmpty
                    ledger.close()
                    if had { ledger.attempt(status: status) }
                }
                await app.aggregator.flush()
            }

            func pick(_ values: [String]) -> String { values.randomElement(using: &random)! }
            func someAd() async throws {
                let micros = [0, 1, 1234, 5_000, 40_000_000][Int.random(in: 0..<5, using: &random)]
                let currency = pick(["BRL", "BRL", "USD", "usd"])
                if currency == "usd" { seen.insert("moeda em minusculas") }
                if micros == 0 { seen.insert("valor zero") }
                if ready.get() == 0 { seen.insert("anuncio antes de pronto") }
                if offScreen { seen.insert("anuncio fora da tela") }
                try await ad(micros, currency, pick(["admob", "admob", "meta"]), pick(["banner", "banner", "rewarded"]))
                if Set(ledger.open.map(\.key)).count > 1 { seen.insert("combinacoes diferentes") }
                if Set(ledger.open.map(\.key)).count < ledger.open.count { seen.insert("soma na mesma combinacao") }
            }

            for _ in 0..<Int.random(in: 8..<30, using: &random) {
                var action = Action.allCases.randomElement(using: &random)!
                if ready.get() == 0, Bool.random(using: &random) { action = .becomeReady }
                trace.append("\(action):\(offScreen ? "fora" : "")\(ready.get() == 0 ? "naopronto" : "")\(ledger.open.count)/\(ledger.waiting.count)/\(ledger.delivered.count)")
                switch action {
                case .ad, .ad2, .ad3:
                    try await someAd()
                case .invalid:
                    seen.insert("entrada invalida")
                    let bad: [(Int, String)] = [(-1, "BRL"), (5, ""), (5, "BRLX")]
                    let chosen = bad[Int.random(in: 0..<3, using: &random)]
                    try await ad(chosen.0, chosen.1, "admob", "banner")
                case .huge:
                    seen.insert("soma acima do teto")
                    try await ad(150_000_000, "BRL", "admob", "banner")
                case .flush:
                    await flush()
                case .leave:
                    seen.insert("sai da tela")
                    offScreen = true
                    let before = ledger.created
                    app.stored.set(0)
                    let had = ready.get() == 1 && !ledger.open.isEmpty
                    if had { ledger.close() }
                    app.center.post(name: Notification.Name("leave"), object: nil)
                    if had {
                        try await settle(before)
                        ledger.attempt(status: status)
                    } else {
                        try await Task.sleep(nanoseconds: 1_000_000)
                    }
                case .comeBack:
                    offScreen = false
                    app.center.post(name: Notification.Name("return"), object: nil)
                case .kill:
                    seen.insert("app morto e reaberto")
                    ledger.open = []
                    offScreen = false
                    app = await App(storage: storage, key: key, server: server, ready: ready)
                    ledger.reopen()
                    ledger.attempt(status: status)
                    await app.queue.process()
                case .down503:
                    seen.insert("servidor 503")
                    status = 503
                    await server.set(status: status)
                case .offline:
                    seen.insert("sem rede")
                    status = 0
                    await server.set(status: status)
                case .refuse400:
                    seen.insert("servidor recusa 400")
                    status = 400
                    await server.set(status: status)
                case .up:
                    status = 200
                    await server.set(status: status)
                case .becomeReady:
                    ready.set(1)
                    app.aggregator.resume()
                case .loseReady:
                    ready.set(0)
                case .slowSend:
                    seen.insert("anuncio durante envio lento")
                    await server.set(delayNs: 3_000_000)
                    await flush()
                    try await someAd()
                    let running = Task { [app] in await app.aggregator.flush() }
                    if ready.get() == 1, !ledger.open.isEmpty { ledger.close(); ledger.attempt(status: status) }
                    await running.value
                    await server.set(delayNs: 0)
                case .dayLater:
                    seen.insert("parado mais de 24 h")
                    if let raw = storage.get(key),
                       var items = try? JSONDecoder().decode([PendingItem].self, from: Data(raw.utf8)) {
                        for index in items.indices { items[index].createdAt! -= 90_000_000 }
                        storage.set(key, value: String(data: try JSONEncoder().encode(items), encoding: .utf8)!)
                    }
                    ledger.waiting = []
                    offScreen = false
                    ledger.open = []
                    app = await App(storage: storage, key: key, server: server, ready: ready)
                    await app.queue.process()
                }
            }

            // The end of every history: server back, SDK ready, app reopened once.
            status = 200
            await server.set(status: status)
            ready.set(1)
            await flush()
            app = await App(storage: storage, key: key, server: server, ready: ready)
            ledger.reopen()
            ledger.attempt(status: status)
            await app.queue.process()

            var got: [String] = []
            var ids: [String] = []
            for body in await server.accepted {
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                for event in try XCTUnwrap(json["events"] as? [[String: Any]]) {
                    let payload = try XCTUnwrap(event["payload"] as? [String: Any])
                    ids.append(try XCTUnwrap(event["id"] as? String))
                    got.append("\(payload["currency"]!)|\(payload["network"]!)|\(payload["format"]!)|\(payload["value_micros"]!)|\(payload["impressions"]!)")
                }
            }
            let right = got.sorted() == ledger.delivered.sorted() && Set(ids).count == ids.count
            for situation in seen {
                appeared[situation, default: 0] += 1
                if !right { wrong[situation, default: 0] += 1 }
            }
            if !right {
                failures += 1
                if failures == 1 {
                    print("[sorteio] \(trace.joined(separator: " "))")
                    print("[sorteio] story \(story) expected \(ledger.delivered.sorted()) got \(got.sorted())")
                }
            }
            storage.remove(key)
        }

        for situation in appeared.keys.sorted() {
            print("[sorteio] \(situation): historias=\(appeared[situation]!) erradas=\(wrong[situation] ?? 0)")
        }
        print("[sorteio] total: historias=500 erradas=\(failures)")
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(appeared.count, 14)
        XCTAssertGreaterThanOrEqual(appeared.values.min() ?? 0, 100, "each situation in at least one history of five")
    }
}
