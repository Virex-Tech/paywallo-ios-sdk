import XCTest
@testable import PaywalloSDK

/// 500 histories with a fixed seed through the real aggregator, batcher and both durable
/// queues, with a fake server. A slow ledger, which calls nothing of the SDK, says which events
/// must exist; after every action it is compared with the disk plus what the server accepted.
/// Never: revenue lost, sent twice, invented or above the server cap, nor a waiting purchase gone.
///
/// `SORTEIO_HISTORIA=12` runs one history and prints its actions.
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

    // MARK: - Reading the wire and the disk without the SDK

    /// Event id -> "user|currency|network|format|micros|impressions". A purchase is its own name.
    private static func read(_ body: Data) -> [String: String] {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let context = json["context"] as? [String: Any],
              let events = json["events"] as? [[String: Any]]
        else {
            let purchase = String(data: body, encoding: .utf8) ?? "?"
            return [purchase: purchase]
        }
        var found: [String: String] = [:]
        for event in events {
            let payload = event["payload"] as? [String: Any] ?? [:]
            let fields = ["currency", "network", "format", "value_micros", "impressions"].map { "\(payload[$0] ?? "?")" }
            found["\(event["id"] ?? "?")"] = (["\(context["distinct_id"] ?? "?")"] + fields).joined(separator: "|")
        }
        return found
    }

    private static func items(_ raw: String?) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: Data((raw ?? "[]").utf8)) as? [[String: Any]]) ?? []
    }

    // MARK: - The world around the SDK

    private final class Life: @unchecked Sendable {
        private let lock = NSLock()
        private var alive = true
        private var working = 0
        var isAlive: Bool { lock.lock(); defer { lock.unlock() }; return alive }
        var isWorking: Bool { lock.lock(); defer { lock.unlock() }; return working > 0 }
        func work(_ change: Int) { lock.lock(); working += change; lock.unlock() }
        func end() { lock.lock(); alive = false; lock.unlock() }
        func whileAlive(_ use: () -> Void) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if alive { use() }
            return alive
        }
    }

    /// A killed app keeps running inside this process: from the kill on it only reads and writes
    /// its own copy, never the disk the next launch uses.
    private final class Disk: NativeStorage, @unchecked Sendable {
        private let life: Life
        private let lock = NSLock()
        private var copy: [String: String] = [:]

        init(service: String, defaults: UserDefaults, life: Life) {
            self.life = life
            super.init(service: service, defaults: defaults)
        }
        override func get(_ key: String) -> String? {
            var value: String?
            if life.whileAlive({ value = super.get(key) }) { return value }
            lock.lock()
            defer { lock.unlock() }
            return copy[key]
        }
        override func set(_ key: String, value: String) -> Bool {
            lock.lock()
            copy[key] = value
            lock.unlock()
            _ = life.whileAlive { _ = super.set(key, value: value) }
            return true
        }
    }

    private actor Server {
        private var status = 200
        private var delayNs: UInt64 = 0
        private var forbidden: Set<String> = []
        private(set) var mayRepeat: Set<String> = []
        private(set) var arrived: Set<String> = []
        private(set) var accepted: [String: String] = [:]
        private(set) var refused: Set<String> = []
        private(set) var problems: [String] = []

        func set(status: Int) { self.status = status }
        func set(delayNs: UInt64) { self.delayNs = delayNs }
        /// Erased or expired: from now on it must not arrive.
        func forbid(_ ids: Set<String>) { forbidden.formUnion(ids.subtracting(arrived)) }
        /// The app died without hearing the answer, so the same id may come again.
        func allowRepeat(_ ids: Set<String>) { mayRepeat.formUnion(ids) }

        func answer(_ body: Data, to life: Life) async -> (ok: Bool, status: Int) {
            guard life.isAlive else { return (ok: false, status: 0) }
            let now = status
            let events = AdRevenueSorteioTests.read(body)
            arrived.formUnion(events.keys)
            for id in events.keys where forbidden.contains(id) { problems.append("arrived after being erased: \(events[id]!)") }
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            for (id, line) in events where now == 200 {
                if accepted[id] != nil, !mayRepeat.contains(id) { problems.append("accepted twice: \(line)") }
                accepted[id] = line
            }
            if now == 400 { refused.formUnion(events.keys) }
            return (ok: now == 200, status: now)
        }
    }

    private final class Name: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 1
        var value: String { lock.lock(); defer { lock.unlock() }; return "user\(number)" }
        func change() { lock.lock(); number += 1; lock.unlock() }
    }

    // MARK: - The real program, wired like `PaywalloClient`

    private final class App {
        let life = Life()
        let center = NotificationCenter()
        let aggregator: AdRevenueAggregator
        let batcher = EventBatcher()
        let revenue: PendingRetry
        let purchases: PendingRetry
        private let server: Server
        private let user: Name
        private let pauseUs: UInt32

        init(defaults: UserDefaults, story: Int, server: Server, user: Name, pauseUs: UInt32) {
            let disk = Disk(service: "sorteio", defaults: defaults, life: life)
            self.server = server
            self.user = user
            self.pauseUs = pauseUs
            revenue = PendingRetry(storage: disk, storageKey: "r\(story)", maxItems: 500, maxAgeMs: 86_400_000)
            purchases = PendingRetry(storage: disk, storageKey: "p\(story)")
            aggregator = AdRevenueAggregator(
                center: center,
                appState: AppStateNotifications(leaving: [Notification.Name("leave")], returning: Notification.Name("return"))
            )
            let batcher = self.batcher
            aggregator.canSend = {
                usleep(pauseUs)
                return batcher.canStore
            }
            aggregator.send = { total in
                await Self.pause(pauseUs) // between taking the sum and storing it
                await batcher.track(name: "ad_revenue", properties: total.properties)
            }
        }

        static func pause(_ us: UInt32) async {
            if us > 0 { try? await Task.sleep(nanoseconds: UInt64(us) * 1_000) }
        }

        func initialize() async {
            let server = self.server, life = self.life, user = self.user, revenue = self.revenue, pauseUs = self.pauseUs
            let poster: PendingRetryPoster = { _, body, _ in await server.answer(body, to: life) }
            await purchases.setPosterForTesting(poster)
            await revenue.setPosterForTesting(poster)
            batcher.initialize(
                post: { _, _, _, _ in },
                contextProvider: {
                    var context = IngestContext()
                    context.distinctId = user.value
                    return context
                },
                store: { url, body in
                    await Self.pause(pauseUs)
                    await revenue.enqueue(url: url, body: body, headers: [:])
                    Self.process(revenue, life, pauseUs)
                }
            )
            process(purchases)
            process(revenue)
            aggregator.resume()
        }

        func process(_ queue: PendingRetry) { Self.process(queue, life, pauseUs) }

        private static func process(_ queue: PendingRetry, _ life: Life, _ pauseUs: UInt32) {
            life.work(1)
            Task {
                await pause(pauseUs) // between storing and sending
                await queue.process()
                life.work(-1)
            }
        }

        func reset() async {
            await aggregator.flush()
            user.change()
        }

        func fullReset() async {
            await aggregator.flush()
            user.change()
            await purchases.dispose()
            await revenue.dispose()
            batcher.dispose()
        }

        func deleteUserData() async {
            await aggregator.discard()?.value
            await purchases.clear()
            await revenue.clear()
            user.change()
        }
    }

    // MARK: - The slow ledger

    private struct Ledger {
        var open: [(combination: String, micros: Int)] = []
        /// Every event that must be on the disk or accepted by the server.
        var events: [String] = []
        var purchases: Set<String> = []

        mutating func close(user: String) {
            var combinations: [String] = []
            for ad in open where !combinations.contains(ad.combination) { combinations.append(ad.combination) }
            for combination in combinations {
                var sum = 0, count = 0
                for ad in open where ad.combination == combination { sum += ad.micros; count += 1 }
                while sum > 100_000_000 {
                    events.append("\(user)|\(combination)|100000000|\(count)")
                    sum -= 100_000_000
                    count = 1
                }
                events.append("\(user)|\(combination)|\(sum)|\(count)")
            }
            open = []
        }
    }

    private enum Action: CaseIterable {
        case ad, twoCombinations, threeCombinations, sameCombination, invalid, huge, flush, leave, comeBack,
             kill, killDuringSend, down503, offline, refuse400, up, adDuringSlowSend, dayLater,
             reset, fullReset, deleteUserData, purchase, fullResetDuringPurchase
    }

    /// Runs one history. Returns the situations it went through, its actions, the longest
    /// wait and the first error.
    private func run(story: Int, defaults: UserDefaults) async throws -> (seen: Set<String>, trace: [String], longest: TimeInterval, error: String?) {
        var random = SplitMix(state: 192 &+ UInt64(story) &* 1_000_003)
        let server = Server()
        let user = Name()
        let pauseUs: UInt32 = [0, 0, 300, 1_000].randomElement(using: &random)!
        var seen: Set<String> = [], trace: [String] = [], ledger = Ledger()
        var error: String?
        var longest: TimeInterval = 0
        var ready = false, offScreen = false, purchaseCount = 0
        if pauseUs > 0 { seen.insert("pausa entre retirar, gravar e enviar") }

        func launch() -> App { App(defaults: defaults, story: story, server: server, user: user, pauseUs: pauseUs) }
        var app = launch()

        func onDisk(_ queue: String) -> [(id: String, line: String)] {
            Self.items(defaults.string(forKey: "\(queue)\(story)")).flatMap { item in
                Self.read(Data(base64Encoded: item["body"] as? String ?? "") ?? Data()).map { (id: $0.key, line: $0.value) }
            }
        }
        func diskIds() -> Set<String> { Set((onDisk("r") + onDisk("p")).map(\.id)) }

        /// Disk first: an event leaves it only after the server accepted it.
        func difference() async -> String? {
            let revenue = onDisk("r"), purchases = Set(onDisk("p").map(\.id))
            let accepted = await server.accepted
            var events = accepted.filter { $0.key != $0.value }
            for event in revenue { events[event.id] = event.line }
            if Set(revenue.map(\.id)).count != revenue.count { return "an event is twice on the disk" }
            if events.values.sorted() != ledger.events.sorted() {
                return "expected \(ledger.events.sorted()) got \(events.values.sorted())"
            }
            let gone = ledger.purchases.subtracting(purchases).subtracting(accepted.keys)
            return gone.isEmpty ? await server.problems.first : "purchase gone: \(gone.sorted())"
        }
        /// By the clock: a busy Mac can hold one task for seconds while the others run.
        func waiting(until done: () async -> Bool) async throws {
            let start = Date()
            while !(await done()), Date().timeIntervalSince(start) < 120 { try await Task.sleep(nanoseconds: 300_000) }
            longest = max(longest, Date().timeIntervalSince(start))
        }
        func check(_ what: String, patient: Bool = false) async throws {
            var found = await difference()
            if patient, found != nil {
                try await waiting {
                    found = await difference()
                    return found == nil
                }
            }
            if let found = found, error == nil { error = "after \(what): \(found)" }
        }
        func rest(_ what: String) async throws {
            try await waiting { !app.life.isWorking }
            let left = diskIds().intersection(await server.accepted.keys).subtracting(await server.mayRepeat)
            if app.life.isWorking || !left.isEmpty, error == nil { error = "after \(what): \(app.life.isWorking ? "still sending" : "accepted and still on disk \(left)")" }
        }
        func initialize() async {
            await app.initialize()
            ready = true
        }
        /// Everything on the disk is gone for good: only what the server accepted remains owed.
        func forgetDisk() async {
            let accepted = await server.accepted
            ledger.events = accepted.filter { $0.key != $0.value }.map(\.value)
            ledger.open = []
        }

        func ad(_ micros: Int, _ currency: String, _ network: String, _ format: String, valid: Bool = true) async throws {
            if valid { ledger.open.append((combination: "\(currency.uppercased())|\(network)|\(format)", micros: micros)) }
            let goesNow = valid && offScreen && ready
            if goesNow { ledger.close(user: user.value) }
            if valid, !ready { seen.insert("anuncio antes de pronto") }
            if valid, offScreen { seen.insert("anuncio fora da tela") }
            app.aggregator.add(valueMicros: micros, currency: currency, network: network, format: format)
            if goesNow { try await check("ad off screen", patient: true) }
        }
        func anAd(_ format: String = "banner") async throws {
            let micros = [0, 1, 1_234, 5_000, 40_000_000].randomElement(using: &random)!
            let currency = ["BRL", "BRL", "USD", "usd"].randomElement(using: &random)!
            if micros == 0 { seen.insert("valor zero") }
            if currency == "usd" { seen.insert("moeda em minusculas") }
            try await ad(micros, currency, ["admob", "admob", "meta"].randomElement(using: &random)!, format)
        }
        func flush() async throws {
            if ready {
                let combinations = Set(ledger.open.map(\.combination)).count
                if combinations > 0 { seen.insert(["uma combinacao", "duas combinacoes", "tres ou mais combinacoes"][min(combinations, 3) - 1]) }
                if ledger.open.count > combinations { seen.insert("soma na mesma combinacao") }
                ledger.close(user: user.value)
            }
            await app.aggregator.flush()
            try await check("flush")
        }

        func leave() async throws {
            seen.insert("sai da tela")
            offScreen = true
            if ready { ledger.close(user: user.value) }
            app.center.post(name: Notification.Name("leave"), object: nil)
            try await check("leave", patient: true)
        }

        if Bool.random(using: &random) { await initialize() }
        for _ in 0..<Int.random(in: 12..<32, using: &random) {
            var action = Action.allCases.randomElement(using: &random)!
            if !ready, Int.random(in: 0..<3, using: &random) == 0 {
                trace.append("initialize")
                await initialize()
            }
            if !ready, [.killDuringSend, .adDuringSlowSend, .deleteUserData, .fullResetDuringPurchase].contains(action) { action = .ad }
            trace.append("\(action)")

            switch action {
            case .ad:
                try await anAd()
            case .twoCombinations:
                for format in ["banner", "rewarded"] { try await anAd(format) }
                if Bool.random(using: &random) { try await flush() }
            case .threeCombinations:
                for format in ["banner", "rewarded", "native"] { try await anAd(format) }
                if Bool.random(using: &random) { try await flush() }
            case .sameCombination:
                for micros in [7, 11] { try await ad(micros, "BRL", "admob", "banner") }
                if Bool.random(using: &random) { try await flush() }
            case .invalid:
                seen.insert("entrada invalida")
                let bad: [(Int, String)] = [(-1, "BRL"), (5, ""), (5, "BRLX"), (50_000_000_001, "BRL")]
                let (micros, currency) = bad.randomElement(using: &random)!
                try await ad(micros, currency, "admob", "banner", valid: false)
            case .huge:
                seen.insert("soma acima do teto")
                try await ad([150_000_000, 250_000_000, 100_000_001].randomElement(using: &random)!, "BRL", "admob", "banner")
            case .flush:
                try await flush()
            case .leave:
                try await leave()
            case .comeBack:
                seen.insert("volta para a tela")
                if !offScreen { try await leave() }
                offScreen = false
                app.center.post(name: Notification.Name("return"), object: nil)
            case .kill, .dayLater:
                try await rest("\(action)")
                app.life.end()
                ready = false
                offScreen = false
                if action == .kill {
                    seen.insert("app morto e reaberto")
                    ledger.open = []
                } else {
                    seen.insert("parado mais de 24 h")
                    await server.forbid(Set(onDisk("r").map(\.id)))
                    let aged = Self.items(defaults.string(forKey: "r\(story)")).map { item -> [String: Any] in
                        var item = item
                        item["createdAt"] = (item["createdAt"] as! Double) - 90_000_000
                        return item
                    }
                    defaults.set(String(data: try JSONSerialization.data(withJSONObject: aged), encoding: .utf8)!, forKey: "r\(story)")
                    await forgetDisk()
                }
                app = launch()
                if action == .dayLater || Bool.random(using: &random) {
                    await initialize()
                    try await rest("reopening")
                }
            case .killDuringSend:
                seen.insert("app morto durante envio")
                await server.set(delayNs: 2_000_000)
                try await anAd()
                try await flush()
                await App.pause([0, 500, 1_500].randomElement(using: &random)!)
                app.life.end()
                await server.allowRepeat(diskIds())
                ledger.open = []
                offScreen = false
                app = launch()
                await server.set(delayNs: 0)
                await initialize()
            case .down503:
                seen.insert("servidor 503")
                await server.set(status: 503)
            case .offline:
                seen.insert("sem rede")
                await server.set(status: 0)
            case .refuse400:
                seen.insert("servidor recusa 400")
                await server.set(status: 400)
            case .up:
                await server.set(status: 200)
            case .adDuringSlowSend:
                seen.insert("anuncio durante envio lento")
                await server.set(delayNs: 2_000_000)
                try await anAd()
                try await flush()
                try await anAd()
                try await flush()
                await server.set(delayNs: 0)
            case .reset:
                seen.insert("reset")
                if ready { ledger.close(user: user.value) }
                await app.reset()
            case .fullReset:
                seen.insert("fullReset")
                if ready { ledger.close(user: user.value) }
                await app.fullReset()
                ready = false
            case .deleteUserData:
                seen.insert("deleteUserData")
                await server.set(delayNs: 2_000_000)
                for format in ["banner", "rewarded", "native"] { try await anAd(format) }
                try await flush()
                let before = diskIds()
                await app.deleteUserData()
                await server.forbid(before)
                try await rest("deleteUserData")
                await server.set(delayNs: 0)
                if !diskIds().isEmpty, error == nil { error = "after deleteUserData: the disk still has \(diskIds().count)" }
                ledger.purchases = []
                let unknown = Set(await server.accepted.keys).count
                await forgetDisk()
                if ledger.events.count > unknown, error == nil { error = "after deleteUserData: invented" }
            case .purchase:
                seen.insert("compra esperando")
                purchaseCount += 1
                ledger.purchases.insert("purchase\(purchaseCount)")
                await app.purchases.save(url: "/x", body: Data("purchase\(purchaseCount)".utf8), headers: [:])
            case .fullResetDuringPurchase:
                seen.insert("fullReset durante envio de compra")
                await server.set(delayNs: 2_000_000)
                for _ in 0..<2 {
                    purchaseCount += 1
                    ledger.purchases.insert("purchase\(purchaseCount)")
                    await app.purchases.enqueue(url: "/x", body: Data("purchase\(purchaseCount)".utf8), headers: [:])
                }
                app.process(app.purchases)
                try await waiting { await server.arrived.contains("purchase\(purchaseCount - 1)") }
                ledger.close(user: user.value)
                await app.fullReset()
                ready = false
                try await rest("fullReset during a purchase")
                await server.set(delayNs: 0)
            }
            try await check("\(action)")
        }

        // The end of every history: server back, everything stored, app reopened once.
        await server.set(status: 200)
        if !ready { await initialize() }
        try await flush()
        try await rest("the last flush")
        app.life.end()
        app = launch()
        await initialize()
        try await rest("the end")
        try await check("the end")
        let undelivered = Set(onDisk("r").map(\.id)).subtracting(await server.refused)
        if !undelivered.isEmpty, error == nil { error = "after the end: never sent \(undelivered.count)" }
        if ledger.events.contains(where: { Int($0.split(separator: "|")[4])! > 100_000_000 }), error == nil { error = "above the cap" }
        return (seen, trace, longest, error)
    }

    func testFiveHundredHistories() async throws {
        NetworkMonitor.shared.initialize()
        for _ in 0..<100 where NetworkMonitor.shared.forceCheck() != .online {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try XCTSkipUnless(NetworkMonitor.shared.isOnline(), "process() does not deliver offline")

        let suite = "com.paywallo.sdk.tests.sorteio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let only = ProcessInfo.processInfo.environment["SORTEIO_HISTORIA"].flatMap(Int.init)
        var appeared: [String: Int] = [:], wrong: [String: Int] = [:]
        var failures: [String] = []
        var slowest: TimeInterval = 0
        var stories = Array(only.map { [$0] } ?? Array(0..<500)).makeIterator()
        try await withThrowingTaskGroup(of: (Int, Set<String>, [String], TimeInterval, String?).self) { group in
            func start() {
                guard let story = stories.next() else { return }
                group.addTask {
                    let (seen, trace, longest, error) = try await self.run(story: story, defaults: defaults)
                    defaults.removeObject(forKey: "r\(story)")
                    defaults.removeObject(forKey: "p\(story)")
                    return (story, seen, trace, longest, error)
                }
            }
            for _ in 0..<4 { start() } // most of a history is waiting
            while let (story, seen, trace, longest, error) = try await group.next() {
                slowest = max(slowest, longest)
                for situation in seen {
                    appeared[situation, default: 0] += 1
                    if error != nil { wrong[situation, default: 0] += 1 }
                }
                if let error = error { failures.append("historia \(story): \(error)") }
                if only != nil || failures.count == 1 && error != nil {
                    print("[sorteio] historia \(story): \(trace.joined(separator: " "))")
                }
                start()
            }
        }

        for situation in appeared.keys.sorted() {
            print("[sorteio] \(situation): historias=\(appeared[situation]!) erradas=\(wrong[situation] ?? 0)")
        }
        print("[sorteio] total: historias=\(only == nil ? 500 : 1) erradas=\(failures.count) maior_espera=\(String(format: "%.1f", slowest))s")
        XCTAssertEqual(failures, [])
        if only == nil {
            XCTAssertEqual(appeared.count, 25)
            XCTAssertGreaterThanOrEqual(appeared.values.min() ?? 0, 100, "each situation in at least one history of five")
        }
    }
}
