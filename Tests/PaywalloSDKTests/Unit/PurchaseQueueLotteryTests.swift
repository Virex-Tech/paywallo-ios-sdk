import Network
import StoreKit
import XCTest
@testable import PaywalloSDK

/// Random stories through the real `EventBatcher`, `TransactionEmitter`, `postWithQueue`,
/// `PendingRetry`, `NetworkMonitor` and `IAPService`, wired in the order `PaywalloClient` wires them. The
/// store, the disk, the network, the server and the clock are simulated, and every answer waits for the
/// story to give it. After each action the disk and the wire are compared with `Ledger`, a slow
/// account that calls nothing of the SDK.
///
/// `SORTEIO_HISTORIAS` and `SORTEIO_SEMENTE` say how many stories and from which seed;
/// `SORTEIO_HISTORIA=12` runs that one alone and prints its actions.
final class PurchaseQueueLotteryTests: XCTestCase {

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

    // MARK: - The wire

    /// `status` 0 is a connection that fell; `accepted` with 0 is an answer lost after the 200.
    private struct Reply {
        let status: Int
        let accepted: Bool
        init(_ status: Int, accepted: Bool? = nil) {
            self.status = status
            self.accepted = accepted ?? (status == 200)
        }
    }

    /// The one event of a request body, read without the SDK.
    private struct Seen {
        let id: String
        let tx: String
        let line: String
        let ts: Double

        init(_ body: Data) {
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let context = json["context"] as? [String: Any] ?? [:]
            let event = (json["events"] as? [[String: Any]])?.first ?? [:]
            let payload = event["payload"] as? [String: Any] ?? [:]
            func text(_ value: Any?) -> String { value.map { "\($0)" } ?? "-" }
            id = text(event["id"])
            tx = text(payload["tx_id"] ?? payload["transaction_id"])
            ts = (event["ts"] as? NSNumber)?.doubleValue ?? 0
            line = [tx, text(payload["type"]), text(payload["product_id"]), text(payload["amount"]),
                    text(payload["currency"]), text(context["distinct_id"])].joined(separator: "|")
        }
    }

    /// Every POST and every pause between two attempts stops here until the story resumes it. What
    /// a dead app left waiting is never resumed.
    private final class Wire: @unchecked Sendable {
        final class Post {
            let life: Int, retry: Bool, seen: Seen
            let resume: (Reply) -> Void
            init(life: Int, retry: Bool, seen: Seen, resume: @escaping (Reply) -> Void) {
                self.life = life
                self.retry = retry
                self.seen = seen
                self.resume = resume
            }
        }
        private let lock = NSLock()
        private var waiting: [Post] = []
        private var pauses: [() -> Void] = []
        private var reads = 0
        private var now = 1_900_000_000_000.0

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var posts: [Post] { locked { waiting } }
        var pauseCount: Int { locked { pauses.count } }
        var clockReads: Int { locked { reads } }
        func readClock() -> Double { locked { reads += 1; return now } }
        func advance(_ ms: Double) { locked { now += ms } }
        func bury() { locked { waiting = []; pauses = [] } }

        func send(_ body: Data, life: Int, retry: Bool) async -> Reply {
            let seen = Seen(body)
            return await withUnsafeContinuation { continuation in
                locked { waiting.append(Post(life: life, retry: retry, seen: seen) { continuation.resume(returning: $0) }) }
            }
        }
        func pause() async {
            await withUnsafeContinuation { continuation in locked { pauses.append { continuation.resume() } } }
        }
        func answer(_ post: Post, _ reply: Reply) {
            locked { waiting.removeAll { $0 === post } }
            post.resume(reply)
        }
        func endPause(_ index: Int) { locked { pauses.remove(at: index) }() }
    }

    /// The App Store: what it sold, and which transactions the app has not finished.
    private final class Store: @unchecked Sendable {
        struct Transaction { let tx: String, product: String, verified: Bool }
        private let lock = NSLock()
        private var sold: [Transaction] = []
        private var unfinished: Set<String> = []
        private var dying: String?
        private var reached = false

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var all: [Transaction] { locked { sold } }
        var open: Set<String> { locked { unfinished } }
        var isDying: Bool { locked { reached } }
        func sell(_ transaction: Transaction) { locked { sold.append(transaction); unfinished.insert(transaction.tx) } }
        /// The app will die when it gets to finishing this one.
        func dieAt(_ tx: String?) { locked { dying = tx; reached = false } }

        func finish(_ tx: String) async {
            if locked({ dying == tx }) {
                locked { reached = true }
                await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
            _ = locked { unfinished.remove(tx) }
        }
    }

    // MARK: - The slow account

    /// What must be true by the rules of 2.11.2: two failed retries and it is dropped, a 4xx stays
    /// on the disk, 50 at most. Two more from this fix: a send that crossed a `fullReset()` or a
    /// network loss spends no attempt, and what waits for the start is not lost.
    private struct Ledger {
        struct Item {
            let sale: Int
            var attempts = 0
            var nextAt: Double
            var inFlight = false
            var dead = false
        }
        enum FirstSend: Equatable { case posting(Int), paused }

        var now = 1_900_000_000_000.0
        var clockReads = 0
        var online = true, measuring = false, queueOn = false, batcherOn = false
        var held: [Int] = []
        var queue: [Item] = []
        var first: [Int: FirstSend] = [:]
        /// Sales of the pass in progress; the first one is on the wire.
        var pass: [Int] = []
        var passTrigger = ""
        var crossed = false
        /// Why a sale may have no trace any more.
        var gone: [Int: String] = [:]
        /// First sends the erase found on their way: the answer may still come, another attempt may not.
        var stopped: Set<Int> = []
        /// Sales of `IAPService` the store still waits for: until the first send ends, or for good if
        /// the app died before that.
        var open: Set<Int> = []
        var dying: Int?

        mutating func closeIfSent(_ sale: Int) {
            if first[sale] == nil, sale != dying { open.remove(sale) }
        }

        var reachable: Bool { measuring && online }
        func index(_ sale: Int) -> Int? { queue.firstIndex { $0.sale == sale } }

        /// Returns the sale that left because all 50 were on the wire.
        @discardableResult
        mutating func reserve(_ sale: Int) -> Int? {
            clockReads += 1
            var victim: Int?
            if queue.count >= 50 {
                let evicted = queue.firstIndex { $0.dead } ?? queue.firstIndex { !$0.inFlight } ?? 0
                if queue[evicted].inFlight { victim = queue[evicted].sale }
                gone[queue.remove(at: evicted).sale] = "teto da fila"
            }
            queue.append(Item(sale: sale, nextAt: now + 60_000, inFlight: true))
            first[sale] = .posting(1)
            return victim
        }

        /// Sales released together reach the disk in any order. `order` is the one they took, which
        /// also decides which of them left when all 50 were on the wire.
        mutating func reorder(_ order: [Int], released: [Int], victims: [Int]) {
            for victim in victims where released.contains(victim) && order.contains(victim) {
                guard let other = released.first(where: { index($0) != nil && !order.contains($0) }), let place = index(other) else { continue }
                queue[place] = Item(sale: victim, nextAt: queue[place].nextAt, inFlight: true)
                gone[victim] = nil
                gone[other] = "teto da fila"
            }
            queue.sort { (order.firstIndex(of: $0.sale) ?? 0) < (order.firstIndex(of: $1.sale) ?? 0) }
        }

        /// True when the sale leaves now, false when it waits for the start.
        mutating func deliver(_ sale: Int) -> Bool {
            if batcherOn {
                reserve(sale)
                return true
            }
            if held.count >= 50 { gone[held.removeFirst()] = "teto da espera" }
            held.append(sale)
            return false
        }

        mutating func process(_ trigger: String) {
            guard queueOn, reachable, pass.isEmpty else { return }
            clockReads += 1
            pass = queue.filter { !$0.inFlight && !$0.dead && $0.nextAt <= now }.map(\.sale)
            passTrigger = trigger
            crossed = false
        }

        mutating func answerRetry(_ reply: Reply) {
            let sale = pass.removeFirst()
            if let index = index(sale) {
                if reply.status == 200 {
                    queue.remove(at: index)
                } else if reply.status == 400 {
                    queue[index].dead = true
                } else if !crossed, reachable {
                    queue[index].attempts += 1
                    if queue[index].attempts == 2 {
                        queue.remove(at: index)
                        gone[sale] = "desistiu"
                    } else {
                        clockReads += 1
                        queue[index].nextAt = now + 300_000
                    }
                }
            }
            crossed = false
            while let next = pass.first {
                if !queueOn || !reachable { pass = [] } else if index(next) == nil { pass.removeFirst() } else { break }
            }
        }

        mutating func answerFirst(_ sale: Int, _ reply: Reply) {
            guard case .posting(let attempt)? = first[sale] else { return }
            let index = index(sale)
            first[sale] = nil
            switch reply.status {
            case 200:
                if let index = index { queue.remove(at: index) }
            case 400:
                if let index = index {
                    queue[index].dead = true
                    queue[index].inFlight = false
                }
            default:
                if attempt == 1 {
                    first[sale] = .paused
                } else if let index = index {
                    clockReads += 1
                    queue[index].inFlight = false
                    queue[index].nextAt = now + 60_000
                }
            }
            closeIfSent(sale)
        }

        mutating func fullReset() {
            queueOn = false
            batcherOn = false
            measuring = false
            if !pass.isEmpty { crossed = true }
        }

        mutating func erase() {
            for sale in held + queue.map(\.sale) { gone[sale] = "apagada" }
            stopped.formUnion(first.keys)
            held = []
            queue = []
        }

        mutating func kill() {
            for sale in held { gone[sale] = "morto antes de iniciar" }
            held = []
            first = [:]
            dying = nil
            pass = []
            for index in queue.indices { queue[index].inFlight = false }
            fullReset()
        }
    }

    // MARK: - One launch of the app

    private final class App {
        let life: Int
        let batcher = EventBatcher()
        var emitter: TransactionEmitter?
        /// The one an app creates by itself, which exists before `initialize()`.
        let service = IAPService(apiClient: PurchaseQueueLotteryTests.api)
        var loaded: String?
        init(life: Int) {
            self.life = life
            service.setTransactionEmitter(TransactionEmitter(
                batcher: batcher,
                // Loaded some time ago: the price of the sale is the one the store charged.
                productProvider: { [unowned self] in $0 == self.loaded ? TestFactories.makeProduct(productId: $0, priceValue: 1.23, currency: "GBP") : nil },
                distinctIdProvider: { "user" }
            ))
        }
    }

    private static let products = ["mensal": (19.9, "BRL"), "anual": (59.99, "USD"), "semanal": (4.5, "EUR")]
    private static let oldRoute = "/sdk/purchases/validate"

    /// `IAPService` has nothing to ask the server for: whatever leaves by here is a mistake.
    private static let api: ApiClient = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return ApiClient(httpClient: HttpClient(baseUrl: "https://api.test.com", session: URLSession(configuration: config)), appKey: "pk_test")
    }()

    // MARK: - One story

    private final class Story {
        struct Sale {
            let kind: String, tx: String, product: String
            let before: Double
            var after = 0.0
            var line = ""
            var eventId: String?
        }

        var random: SplitMix
        let wire = Wire()
        let store = Store()
        let defaults: UserDefaults
        let key = PaywalloConstants.pendingRetryKey
        var ledger = Ledger()
        var app = App(life: 1)
        var user = 1
        var sales: [Sale] = []
        var pauseOrder: [Int] = []
        var accepted: [String: Int] = [:]
        var mayRepeat: Set<String> = []
        var erased: Set<String> = []
        /// On the wire when `deleteUserData()` ran, so already out.
        var outBeforeErase: [Wire.Post] = []
        var failedStarts = 0
        var seen: Set<String> = []
        var trace: [String] = []
        var error: String?
        var stoppedInThePause = 0
        private var parsed: (raw: String, rows: [String], order: [String]) = ("", [], [])
        private var bodies: [String: String] = [:]

        init(seed: UInt64, defaults: UserDefaults) {
            random = SplitMix(state: seed)
            self.defaults = defaults
        }

        func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

        // MARK: Comparing

        private func disk() -> (rows: [String], order: [String]) {
            let raw = defaults.string(forKey: key) ?? "[]"
            if raw == parsed.raw { return (parsed.rows, parsed.order) }
            let items = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]) ?? []
            var order: [String] = []
            let rows = items.map { item -> String in
                let body = item["body"] as? String ?? "", old = item["url"] as? String == PurchaseQueueLotteryTests.oldRoute
                let event = bodies[body] ?? {
                    let data = Data(base64Encoded: body) ?? Data(), seen = Seen(data)
                    bodies[body] = old ? String(decoding: data, as: UTF8.self) : "\(seen.id)|\(seen.line)"
                    return bodies[body]!
                }()
                order.append(String(event.prefix { $0 != "|" }))
                // The mark of the old route reaches the disk with the next write: see the end of `run()`.
                return "\(event) attempts=\(item["attempts"] ?? "?") nextAt=\((item["nextAt"] as? NSNumber)?.int64Value ?? -1) dead=\(old || item["deadLetter"] as? Bool ?? false)"
            }
            parsed = (raw, rows.sorted(), order)
            return (parsed.rows, order)
        }

        private func difference() -> String? {
            let disk = disk()
            // First what may never happen, straight from the disk and the server.
            for (index, sale) in sales.enumerated() where ledger.gone[index] == nil && !ledger.held.contains(index) {
                guard let id = sale.eventId else { return "\(sale.tx) never left the SDK" }
                if accepted[id] == nil, !disk.order.contains(id) { return "LOST \(sale.line)" }
            }
            for post in wire.posts where erased.contains(post.seen.id) && !outBeforeErase.contains(where: { $0 === post }) { return "sent after deleteUserData(): \(post.seen.line)" }

            let rows = ledger.queue.map { item -> String in
                let sale = sales[item.sale]
                return "\(sale.eventId ?? "?")|\(sale.line) attempts=\(item.attempts) nextAt=\(Int64(item.nextAt)) dead=\(item.dead)"
            }.sorted()
            if disk.rows != rows {
                return "disk has \(Set(disk.rows).subtracting(rows).sorted()), should have \(Set(rows).subtracting(disk.rows).sorted())"
            }
            var posting = ledger.first.compactMap { $0.value == .paused ? nil : "first \(sales[$0.key].eventId ?? "?")" }
            if let retry = ledger.pass.first { posting.append("retry \(sales[retry].eventId ?? "?")") }
            let open = Set(ledger.open.map { sales[$0].tx } + store.all.filter { !$0.verified }.map(\.tx))
            if store.open != open { return "unfinished in the store \(store.open.sorted()), should be \(open.sorted())" }
            let posts = wire.posts.map { "\($0.retry ? "retry" : "first") \($0.seen.id)" }.sorted()
            if posts != posting.sorted() { return "on the wire \(posts), should be \(posting.sorted())" }
            if wire.pauseCount != pauseOrder.count { return "\(wire.pauseCount) pauses, should be \(pauseOrder.count)" }
            if wire.clockReads != ledger.clockReads { return "\(wire.clockReads) clock reads, should be \(ledger.clockReads)" }
            return nil
        }

        private func wait(until done: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(8)
            var rounds: UInt64 = 0
            while !done() {
                if Date() > deadline { return false }
                rounds += 1
                if rounds < 20 { await Task.yield() } else { try? await Task.sleep(nanoseconds: min(rounds * 2_000, 1_000_000)) }
            }
            return true
        }

        private func check(_ action: String) async {
            trace.append(action)
            guard error == nil else { return }
            // Lets a `process()` that has nothing to do run before the story goes on.
            await MainActor.run {}
            _ = await PendingRetry.shared.size()
            var last: String?
            let equal = await wait { last = self.difference(); return last == nil }
            if !equal { error = "after \(action): \(last ?? "?")" }
        }

        // MARK: Actions

        /// Ties sales that just left to the event id each one got, and checks what went out.
        private func bind(_ waiting: [Int], held: Bool) async {
            var left = waiting
            let known = Set(sales.compactMap(\.eventId))
            let arrived = await wait { self.wire.posts.filter { !known.contains($0.seen.id) }.count >= left.count }
            guard arrived else {
                error = error ?? "after \(trace.last ?? "?"): \(left.map { sales[$0].tx }) did not leave"
                return
            }
            for post in wire.posts where !known.contains(post.seen.id) {
                let fits = left.first {
                    sales[$0].tx == post.seen.tx && post.seen.ts >= sales[$0].before && (!held || post.seen.ts <= sales[$0].after)
                }
                guard let sale = fits else {
                    error = error ?? "unknown or with another time: \(post.seen.line) \(post.seen.ts)"
                    return
                }
                left.removeAll { $0 == sale }
                let expected = line(sales[sale])
                if post.seen.line != expected { error = error ?? "sent \(post.seen.line), should be \(expected)" }
                sales[sale].eventId = post.seen.id
                sales[sale].line = post.seen.line
            }
        }

        private func line(_ sale: Sale) -> String {
            let (amount, currency) = PurchaseQueueLotteryTests.products[sale.product]!
            let price = sale.kind == "canceled" ? "-|-" : "\(NSNumber(value: amount))|\(currency)"
            return "\(sale.tx)|\(sale.kind)|\(sale.product)|\(price)|user\(user)"
        }

        func sale(repeating: Int? = nil, as notice: String? = nil) async {
            let fromStore = ["renewed", "refunded", "canceled"]
            var kinds = ["completed", "IAPService"]
            if app.emitter != nil { kinds += fromStore }
            var kind = notice ?? repeating.map { sales[$0].kind } ?? kinds.randomElement(using: &random)!
            if fromStore.contains(kind), app.emitter == nil { return }
            let bought = kind == "IAPService"
            if bought { kind = "completed" }
            let product = repeating.map { sales[$0].product } ?? PurchaseQueueLotteryTests.products.keys.sorted().randomElement(using: &random)!
            let tx = repeating.map { sales[$0].tx } ?? "tx\(sales.count)"
            if bought {
                app.loaded = chance(50) ? product : nil
                seen.insert("compra pelo IAPService \(app.loaded == nil ? "sem" : "com") produto carregado")
            } else if notice != nil {
                seen.insert("a loja entrega de novo na reabertura")
            } else {
                seen.insert(["completed": "superwall", "renewed": "renovação", "refunded": "reembolso", "canceled": "cancelamento"][kind]!)
                if repeating != nil { seen.insert("aviso repetido") }
            }
            let index = sales.count
            sales.append(Sale(kind: kind, tx: tx, product: product, before: (Date().timeIntervalSince1970 * 1000).rounded(.down)))
            if fromStore.contains(kind) {
                app.emitter?.emitTransactionUpdate(type: kind, productId: product, transactionId: tx)
            } else if bought {
                store.sell(.init(tx: tx, product: product, verified: true))
                await buy(tx, product)
            } else {
                let (amount, currency) = PurchaseQueueLotteryTests.products[product]!
                app.batcher.enqueue(name: "transaction", properties: [
                    "type": AnyCodable(kind), "transaction_id": AnyCodable(tx), "product_id": AnyCodable(product),
                    "amount": AnyCodable(amount), "currency": AnyCodable(currency),
                ], priority: .critical)
            }
            sales[index].after = Date().timeIntervalSince1970 * 1000
            let action = "sale \(tx) \(bought ? "by IAPService" : kind)"
            if ledger.queue.count >= 50, ledger.batcherOn { seen.insert("teto de 50 na fila") }
            if ledger.deliver(index) {
                if bought { ledger.open.insert(index) }
                await bind([index], held: false)
            } else {
                seen.insert(app.emitter == nil ? "venda antes de iniciar" : "venda entre fullReset e o início")
                if ledger.held.count == 50, ledger.gone.values.contains("teto da espera") { seen.insert("51 à espera do início") }
            }
            await check(action)
        }

        /// What `IAPService.purchase()` does once the store sold and Apple verified.
        private func buy(_ tx: String, _ product: String) async {
            let (amount, currency) = PurchaseQueueLotteryTests.products[product]!
            let service = app.service, store = self.store, erasures = UserDataErasure.count
            Task {
                await UserDataErasure.asked.withValue(erasures) {
                    await service.settle(purchase: Self.purchase(tx, product), amount: Decimal(string: "\(amount)")!, currency: currency, paywallId: nil, variantId: nil) { await store.finish(tx) }
                }
            }
            // Waiting for the start, the event has to be there before the story goes on.
            if !ledger.batcherOn, !(await wait { !store.open.contains(tx) }) { error = error ?? "\(tx) was never finished" }
        }

        private static func purchase(_ tx: String, _ product: String) -> Purchase {
            Purchase(productId: product, transactionId: tx, transactionDate: 0, receipt: "jws", platform: .ios)
        }

        /// The store sold, and Apple could not verify it.
        func unverifiedPurchase() async {
            seen.insert("compra não verificada")
            let tx = "falsa\(store.all.count)"
            store.sell(.init(tx: tx, product: "mensal", verified: false))
            if (try? StoreKitManager.verified(VerificationResult.unverified(tx, .invalidSignature))) != nil { await buy(tx, "mensal") }
            await check("unverified purchase")
        }

        func restore() async {
            seen.insert("restore")
            if !ledger.open.isEmpty { seen.insert("restore com compra por fechar") }
            let store = self.store
            let owned = store.all.compactMap { try? StoreKitManager.verified($0.verified ? .verified($0) : .unverified($0, .invalidSignature)) }
            let restored = await app.service.restore(owned.map { sold in (Self.purchase(sold.tx, sold.product), { await store.finish(sold.tx) }) })
            if restored.map(\.transactionId) != owned.map(\.tx) { error = error ?? "restored \(restored.map(\.transactionId))" }
            ledger.open = []
            await check("restore")
        }

        /// The first send ends, whatever the answer, and the app dies before telling the store.
        func dieBeforeFinishing() async {
            await start()
            for _ in 0..<20 where error == nil {
                await sale()
                if let last = sales.indices.last, ledger.open.contains(last) { break }
            }
            guard let index = sales.indices.last, ledger.open.contains(index), ledger.first[index] != nil else { return }
            seen.insert("morte entre emitir e fechar")
            store.dieAt(sales[index].tx)
            ledger.dying = index
            while error == nil, let step = ledger.first[index] {
                if step == .paused {
                    await endPause(pauseOrder.firstIndex(of: index)!)
                } else if let post = wire.posts.first(where: { !$0.retry && $0.seen.id == sales[index].eventId }) {
                    await answer(post, aReply())
                }
            }
            if error == nil, !(await wait { self.store.isDying }) { error = "\(sales[index].tx) never got to be finished" }
            await kill()
        }

        func network(_ online: Bool) async {
            guard ledger.online != online else { return }
            if online { seen.insert("rede que cai e volta") }
            ledger.online = online
            if ledger.measuring {
                NetworkMonitor.shared.pathChanged(online ? .satisfied : .unsatisfied, from: NetworkMonitor.shared.monitor)
                if online { ledger.process("pela rede") }
            }
            await check(online ? "network up" : "network down")
        }

        private func measure() {
            NetworkMonitor.shared.initialize()
            let monitor = NetworkMonitor.shared.monitor
            // The network of the Mac stays out of the story.
            monitor?.pathUpdateHandler = nil
            monitor?.cancel()
            NetworkMonitor.shared.pathChanged(ledger.online ? .satisfied : .unsatisfied, from: monitor)
            ledger.measuring = true
        }

        /// The steps of `doInit`. It fails at the API address, before the queue and the batcher.
        func start(failing: Bool = false) async {
            guard !ledger.batcherOn else { return }
            if failing {
                failedStarts += 1
                measure()
                return await check("failed start")
            }
            if failedStarts > 0 { seen.insert(failedStarts == 1 ? "início que falha uma vez" : "início que falha duas vezes") }
            failedStarts = 0
            if ledger.crossed { seen.insert("início antes da resposta") }
            let life = app.life, wire = self.wire
            measure()
            await PendingRetry.shared.initialize { _, body, _ in
                let reply = await wire.send(body, life: life, retry: true)
                return (ok: reply.status == 200, status: reply.status)
            }
            ledger.queueOn = true
            ledger.process("pela abertura")
            await check("start of the queue")
            if chance(20) { await sale() }

            let deps = QueueDeps(getAppKey: { "pk_test" }, isDebug: { false }, post: { _, body, _ in
                let reply = await wire.send(body, life: life, retry: false)
                if reply.status == 0 { throw URLError(.networkConnectionLost) }
                return HttpResponse<Data>(ok: reply.status == 200, status: reply.status, data: Data(), headers: [:])
            })
            let released = ledger.held
            ledger.held = []
            ledger.batcherOn = true
            app.batcher.initialize(
                post: { await postWithQueue(deps: deps, url: $0, payload: $1, label: $2, priority: $3) },
                contextProvider: { IngestContext() },
                distinctIdProvider: { [unowned self] in "user\(self.user)" }
            )
            let victims = released.compactMap { ledger.reserve($0) }
            trace.append("release of \(released.count)")
            await bind(released, held: true)
            let order = disk().order
            ledger.reorder(order.compactMap { id in sales.firstIndex { $0.eventId == id } }, released: released, victims: victims)
            let opened = app.emitter == nil
            if opened {
                app.emitter = TransactionEmitter(
                    batcher: app.batcher,
                    productProvider: { id in
                        PurchaseQueueLotteryTests.products[id].map { TestFactories.makeProduct(productId: id, priceValue: $0.0, currency: $0.1) }
                    },
                    distinctIdProvider: { "user" }
                )
            }
            await check("start of the batcher")
            // `Transaction.updates` brings back, once per launch, what the app did not finish.
            if opened { for sale in ledger.open.sorted() { await self.sale(repeating: sale, as: "renewed") } }
        }

        func reset() async {
            seen.insert("reset")
            user += 1
            await check("reset")
        }

        func fullReset() async {
            if ledger.first.values.contains(where: { _ in true }) { seen.insert("fullReset no primeiro envio") }
            if !ledger.pass.isEmpty, ledger.queueOn { seen.insert("fullReset no reenvio \(ledger.passTrigger)") }
            user += 1
            await PendingRetry.shared.dispose()
            NetworkMonitor.shared.dispose()
            app.batcher.dispose()
            ledger.fullReset()
            await check("fullReset")
        }

        func deleteUserData() async {
            seen.insert("deleteUserData")
            if !ledger.held.isEmpty { seen.insert("deleteUserData com venda à espera do início") }
            if !ledger.pass.isEmpty { seen.insert("deleteUserData no reenvio") }
            if ledger.first.values.contains(.paused) { seen.insert("deleteUserData entre duas tentativas") }
            if ledger.first.values.contains(.posting(1)) { seen.insert("deleteUserData no primeiro envio") }
            app.batcher.beginErasure()
            await PendingRetry.shared.clear()
            outBeforeErase = wire.posts
            for sale in ledger.queue.map(\.sale) + ledger.first.keys + ledger.pass { erased.insert(sales[sale].eventId ?? "?") }
            ledger.erase()
            user += 1
            await check("deleteUserData")
        }

        /// The process dies. The server may have accepted what was on the wire.
        func kill() async {
            seen.insert("app morto e reaberto")
            if !ledger.held.isEmpty { seen.insert("app morto com venda à espera do início (perde, sai na conta)") }
            for post in wire.posts where chance(50) {
                accepted[post.seen.id, default: 0] += 1
                mayRepeat.insert(post.seen.id)
            }
            wire.bury()
            store.dieAt(nil)
            pauseOrder = []
            ledger.kill()
            failedStarts = 0
            app = App(life: app.life + 1)
            await PendingRetry.shared.relaunchForTesting(storage: NativeStorage(service: "sorteio", defaults: defaults))
            NetworkMonitor.shared.dispose()
            RetryCircuitBreaker.shared.reset()
            await check("kill")
        }

        func advance(_ ms: Double) async {
            wire.advance(ms)
            ledger.now += ms
            if ledger.queueOn {
                Task { await PendingRetry.shared.process() }
                ledger.process("pelo relógio")
            }
            await check("+\(Int(ms / 1_000)) s")
        }

        func aReply(_ statuses: [Int] = [200, 200, 200, 400, 429, 503, 0, -1]) -> Reply {
            var status = statuses.randomElement(using: &random)!
            if !ledger.online, status > 0 { status = [0, -1].randomElement(using: &random)! }
            seen.insert([0: "queda", -1: "resposta perdida"][status] ?? "resposta \(status)")
            return status == -1 ? Reply(0, accepted: true) : Reply(status)
        }

        func answer(_ post: Wire.Post, _ reply: Reply) async {
            let id = post.seen.id
            guard let sale = sales.firstIndex(where: { $0.eventId == id }) else { return }
            if reply.accepted {
                if accepted[id] != nil, !mayRepeat.contains(id) { error = error ?? "ACCEPTED TWICE \(post.seen.line)" }
                accepted[id, default: 0] += 1
                if reply.status != 200 { mayRepeat.insert(id) }
            }
            if post.retry {
                if ledger.crossed, !ledger.queueOn { seen.insert("início depois da resposta") }
                ledger.answerRetry(reply)
                if ledger.gone[sale] == "desistiu" { seen.insert("desiste após dois reenvios") }
            } else {
                ledger.answerFirst(sale, reply)
                if ledger.first[sale] == .paused { pauseOrder.append(sale) }
            }
            wire.answer(post, reply)
            await check("answer \(reply.status)\(reply.accepted && reply.status == 0 ? " lost" : "") to \(post.retry ? "retry" : "first") \(post.seen.tx)")
        }

        func endPause(_ index: Int) async {
            let sale = pauseOrder.remove(at: index), stopped = ledger.stopped.contains(sale)
            ledger.first[sale] = stopped ? nil : .posting(2)
            ledger.closeIfSent(sale)
            wire.endPause(index)
            if stopped {
                stoppedInThePause += 1
                // Time for an attempt that must not come to reach the wire.
                for _ in 0..<50 { await Task.yield() }
            }
            await check("\(stopped ? "no " : "")second attempt of \(sales[sale].tx)")
        }

        // MARK: Scenes

        func someAnswer() async {
            if !pauseOrder.isEmpty, chance(60) { return await endPause(Int.random(in: 0..<pauseOrder.count, using: &random)) }
            if let post = wire.posts.randomElement(using: &random) { await answer(post, aReply()) }
        }

        /// Answers everything in progress, including what each answer starts.
        func answerAll(_ statuses: [Int] = [200, 200, 200, 400, 429, 503, 0, -1]) async {
            for _ in 0..<400 where error == nil {
                if let post = wire.posts.first { await answer(post, aReply(statuses)) } else if !pauseOrder.isEmpty { await endPause(0) } else { return }
            }
        }

        func noise() async {
            guard chance(35) else { return }
            switch Int.random(in: 0..<8, using: &random) {
            case 0...3: await someAnswer()
            case 4: await network(!ledger.online)
            case 5: await advance([30_000, 61_000, 301_000].randomElement(using: &random)!)
            case 6: await reset()
            default: await sale()
            }
        }

        func someSales() async {
            let count = Int.random(in: 1...3, using: &random)
            seen.insert(["uma venda", "duas vendas", "três vendas"][count - 1])
            for _ in 0..<count {
                await sale()
                await noise()
            }
        }

        /// Sales on the disk that failed their first send and are due, with the network up.
        func dueSales(resend: String) async {
            await start()
            await network(true)
            await someSales()
            await answerAll([429, 503, 0, -1])
            if resend == "rede" {
                await network(false)
                await advance(301_000)
                await network(true)
            } else {
                await advance(301_000)
            }
        }

        func resetInTheMiddle() async {
            if chance(75) { await fullReset() }
            if chance(40) { await sale() }
            if chance(50) {
                await start()
                await someAnswer()
            } else {
                await someAnswer()
                await start()
            }
        }

        func scene() async {
            switch Int.random(in: 0..<10, using: &random) {
            case 0:
                await start()
                await someSales()
                await answerAll()
            case 1:
                await start()
                await someSales()
                await resetInTheMiddle()
            case 2, 3:
                await dueSales(resend: "relógio")
                await resetInTheMiddle()
            case 4, 5:
                await dueSales(resend: "rede")
                await resetInTheMiddle()
            case 6, 7:
                if chance(50) { await kill() } else { await fullReset() }
                if chance(35) { for _ in 0..<51 { await sale() } }
                await someSales()
                if chance(35) {
                    await kill()
                    await someSales()
                }
                for _ in 0..<[0, 1, 1, 2, 2].randomElement(using: &random)! { await start(failing: true) }
                await noise()
                await start()
            case 8:
                if chance(70) { await dueSales(resend: "relógio") } else { await someSales() }
                if chance(60) {
                    await start()
                    await sale()
                    for post in wire.posts where !post.retry { await answer(post, aReply([429, 503, 0, -1])) }
                    if chance(70) { await sale() }
                }
                if chance(70) {
                    await fullReset()
                    await sale()
                }
                await deleteUserData()
            default:
                await dueSales(resend: "relógio")
                await kill()
                await start()
                if chance(50) { await resetInTheMiddle() }
            }
            if chance(30), let last = sales.indices.last, sales[last].tx.hasPrefix("tx") { await sale(repeating: last) }
            if chance(15) { await unverifiedPurchase() }
            if chance(15) { await dieBeforeFinishing() }
            if chance(20) { await restore() }
            await noise()
        }

        /// What 2.11.2 left on the disk: some sales and validations, or almost the 50 that fit.
        func fillTheDisk(_ count: ClosedRange<Int>, dueInMs: Double) async {
            seen.insert(count.upperBound == 50 ? "fila quase cheia de outra abertura" : "fila curta de outra abertura")
            var items: [[String: Any]] = []
            for n in 0..<Int.random(in: count, using: &random) {
                var sale = Sale(kind: "completed", tx: "old\(n)", product: "mensal", before: 0)
                sale.eventId = "event-old\(n)"
                sale.line = "old\(n)|completed|mensal|19.9|BRL|user0"
                sales.append(sale)
                let old = n % 7 == 1, dead = old || n % 17 == 3, attempts = n % 2
                if old {
                    seen.insert("item antigo de validate na fila")
                    sales[n].eventId = "validate-old\(n)"
                    sales[n].line = "old\(n)"
                }
                let body: [String: Any] = [
                    "context": ["distinct_id": "user0"],
                    "events": [["id": sale.eventId!, "ts": 1, "name": "transaction", "payload": [
                        "transaction_id": sale.tx, "type": "completed", "product_id": "mensal", "amount": 19.9, "currency": "BRL",
                    ] as [String: Any]] as [String: Any]],
                ]
                let data = old ? Data("validate-old\(n)|old\(n)".utf8) : (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
                var item: [String: Any] = [
                    "id": "old\(n)", "url": old ? PurchaseQueueLotteryTests.oldRoute : "/sdk/ingest/batch", "headers": ["X-App-Key": "pk_test"],
                    "attempts": attempts, "body": data.base64EncodedString(), "nextAt": ledger.now + dueInMs, "inFlight": n % 5 == 0,
                ]
                if dead, !old { item["deadLetter"] = true }
                items.append(item)
                ledger.queue.append(Ledger.Item(sale: n, attempts: attempts, nextAt: ledger.now + dueInMs, dead: dead))
            }
            let raw = (try? JSONSerialization.data(withJSONObject: items)).flatMap { String(data: $0, encoding: .utf8) }
            defaults.set(raw, forKey: key)
            await check("disk of another launch")
        }

        func run() async {
            let wire = self.wire
            PendingRetry.nowMs = { wire.readClock() }
            RetryTiming.sleep = { _ in await wire.pause() }
            defaults.removeObject(forKey: key)
            NetworkMonitor.shared.dispose()
            RetryCircuitBreaker.shared.reset()
            await PendingRetry.shared.relaunchForTesting(storage: NativeStorage(service: "sorteio", defaults: defaults))

            if chance(30) { await fillTheDisk(48...50, dueInMs: 7_200_000) } else if chance(45) { await fillTheDisk(2...5, dueInMs: 0) }
            let left = defaults.string(forKey: key)
            for _ in 0..<Int.random(in: 4...7, using: &random) where error == nil { await scene() }

            // The end every app hopes for: open, online and with a healthy server.
            if chance(50) { await kill() }
            await start()
            await network(true)
            for _ in 0..<4 where error == nil {
                await answerAll([200])
                await advance(7_300_000)
            }
            if error == nil, ledger.queue.contains(where: { !$0.dead }) { error = "still on the disk at the end: \(ledger.queue)" }
            let end = defaults.string(forKey: key) ?? "[]"
            for item in (try? JSONSerialization.jsonObject(with: Data(end.utf8)) as? [[String: Any]]) ?? [] where end != left {
                if item["url"] as? String == PurchaseQueueLotteryTests.oldRoute, item["deadLetter"] as? Bool != true { error = error ?? "the old route is not marked on the disk" }
            }
            if let asked = MockURLProtocol.capturedRequests.first { error = error ?? "IAPService asked for \(asked.url?.path ?? "?")" }
        }
    }

    // MARK: - Running

    override func tearDown() async throws {
        RetryTiming.sleep = Self.realSleep
        PendingRetry.nowMs = { Date().timeIntervalSince1970 * 1000 }
        NetworkMonitor.shared.dispose()
        RetryCircuitBreaker.shared.reset()
        await PendingRetry.shared.relaunchForTesting(storage: .shared)
    }

    private static let realSleep = RetryTiming.sleep

    func testNoPurchaseIsLostSentTwiceOrSentAfterBeingErased() async throws {
        _ = Self.realSleep
        let environment = ProcessInfo.processInfo.environment
        let seed = environment["SORTEIO_SEMENTE"].flatMap { UInt64($0) } ?? 2113
        let only = environment["SORTEIO_HISTORIA"].flatMap { Int($0) }
        let count = environment["SORTEIO_HISTORIAS"].flatMap { Int($0) } ?? 40

        let suite = "com.paywallo.sdk.tests.sorteio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        MockURLProtocol.reset()
        var appeared: [String: Int] = [:], wrong: [String: Int] = [:], gone: [String: Int] = [:]
        var stories = 0, handed = 0, errors = 0, stopped = 0
        for number in only.map({ $0...$0 }) ?? 0...(count - 1) {
            let story = Story(seed: seed &+ UInt64(number) &* 1_000_003, defaults: defaults)
            await story.run()
            stories += 1
            handed += story.sales.count
            stopped += story.stoppedInThePause
            for why in story.ledger.gone.values { gone[why, default: 0] += 1 }
            for situation in story.seen {
                appeared[situation, default: 0] += 1
                if story.error != nil { wrong[situation, default: 0] += 1 }
            }
            if only != nil { print(story.trace.joined(separator: "\n")) }
            if let error = story.error {
                errors += 1
                XCTFail("story \(number) of seed \(seed): \(error)\n  \(story.trace.suffix(25).joined(separator: " > "))")
                if errors == 3 { break }
            }
        }

        for (situation, times) in appeared.sorted(by: { $0.key < $1.key }) {
            print("situação: \(situation) | apareceu em \(times) de \(stories) | errou em \(wrong[situation] ?? 0)")
        }
        print("saída prevista pelas regras: \(gone.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")
        print("envio parado entre duas tentativas pelo deleteUserData: \(stopped)")
        print("total: historias=\(stories) vendas=\(handed) erros=\(errors) semente=\(seed)")
    }
}

/// The moments of the queue that need the clock or the network moved by hand.
final class PurchaseQueueTimingTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 1_900_000_000_000.0
        var now: Double { lock.lock(); defer { lock.unlock() }; return value }
        func advance(_ ms: Double) { lock.lock(); value += ms; lock.unlock() }
    }

    private actor Server {
        private(set) var arrived: [String] = []
        private(set) var cut = 0
        private var open = true
        private var status = 200
        func set(open: Bool, status: Int = 200) { self.open = open; self.status = status }

        /// As `URLSession`: a cancelled task gives up on the request.
        func answer(_ body: Data) async -> (ok: Bool, status: Int) {
            arrived.append(String(data: body, encoding: .utf8) ?? "")
            while !open {
                do { try await Task.sleep(nanoseconds: 2_000_000) } catch {
                    cut += 1
                    return (ok: false, status: 0)
                }
            }
            return (ok: status == 200, status: status)
        }
    }

    private let clock = Clock()
    private let server = Server()
    private var suite = ""
    private var storage: NativeStorage!

    override func setUp() async throws {
        suite = "com.paywallo.sdk.tests.timing.\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        let clock = self.clock
        PendingRetry.nowMs = { clock.now }
        measureOnline()
    }

    override func tearDown() async throws {
        PendingRetry.nowMs = { Date().timeIntervalSince1970 * 1000 }
        PendingRetry.processIntervalMs = PaywalloConstants.pendingRetryProcessIntervalMs
        NetworkMonitor.shared.dispose()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    /// The network of the Mac stays out: only the test moves it.
    private func measureOnline() {
        NetworkMonitor.shared.dispose()
        NetworkMonitor.shared.initialize()
        NetworkMonitor.shared.monitor?.pathUpdateHandler = nil
        NetworkMonitor.shared.monitor?.cancel()
        network(.satisfied)
    }

    private func network(_ status: NWPath.Status) {
        NetworkMonitor.shared.pathChanged(status, from: NetworkMonitor.shared.monitor)
    }

    private func queue(_ sales: [String], attempts: Int, dueInMs: Double) throws -> PendingRetry {
        let items = sales.map {
            PendingItem(id: $0, url: "/x", body: Data($0.utf8), headers: [:], attempts: attempts, nextAt: clock.now + dueInMs, inFlight: false, deadLetter: nil)
        }
        storage.set("queue", value: String(data: try JSONEncoder().encode(items), encoding: .utf8)!)
        return PendingRetry(storage: storage, storageKey: "queue")
    }

    private func start(_ queue: PendingRetry) async {
        let server = self.server
        await queue.initialize { _, body, _ in await server.answer(body) }
    }

    private func onDisk() async -> [String] {
        await PendingRetry(storage: storage, storageKey: "queue").snapshot().map { "\($0.id) \($0.attempts)" }
    }

    private func wait(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<5_000 {
            if await done() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    /// The retry of the 30 s clock, and not the one of the start, is on the wire when the app calls
    /// `fullReset()`: the POST goes on, and its failure does not drop the sale on its last attempt.
    func testFullResetDoesNotCutTheRetryOfTheClock() async throws {
        PendingRetry.processIntervalMs = 5
        for status in [200, 503] {
            await server.set(open: false)
            let retry = try queue(["venda"], attempts: 1, dueInMs: 60_000)
            await start(retry)
            let before = await server.arrived.count
            clock.advance(61_000)
            let sent = await wait { await self.server.arrived.count == before + 1 }
            XCTAssertTrue(sent)

            await retry.dispose()
            try await Task.sleep(nanoseconds: 20_000_000)
            await server.set(open: true, status: status)
            let left = await wait { await self.onDisk() == (status == 200 ? [] : ["venda 1"]) }
            try await Task.sleep(nanoseconds: 20_000_000)
            let cut = await server.cut, disk = await onDisk()
            XCTAssertTrue(left, "status \(status): \(disk)")
            XCTAssertEqual(disk, status == 200 ? [] : ["venda 1"])
            XCTAssertEqual(cut, 0, "dispose() cut the POST")
        }
    }

    /// The network falls during the last attempt of the first sale: none of the three pays for it.
    func testNetworkLossDuringARetryDropsNoSale() async throws {
        let retry = try queue(["venda_1", "venda_2", "venda_3"], attempts: 1, dueInMs: 0)
        await server.set(open: false)
        await start(retry)
        let sent = await wait { await self.server.arrived.count == 1 }
        XCTAssertTrue(sent)

        network(.unsatisfied)
        await server.set(open: true, status: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        let arrived = await server.arrived, disk = await onDisk()
        XCTAssertEqual(arrived, ["venda_1"])
        XCTAssertEqual(disk, ["venda_1 1", "venda_2 1", "venda_3 1"])

        await server.set(open: true)
        network(.satisfied)
        let empty = await wait { await self.onDisk().isEmpty }
        let all = await server.arrived
        XCTAssertTrue(empty)
        XCTAssertEqual(all, ["venda_1", "venda_1", "venda_2", "venda_3"])
        await retry.dispose()
    }

    /// A first send slower than the first retry, with `fullReset()` and `initialize()` in between.
    func testASlowFirstSendIsNotRepeatedAfterFullReset() async throws {
        let retry = try queue([], attempts: 0, dueInMs: 0)
        await start(retry)
        let reservation = await retry.reserve(url: "/x", body: Data("lenta".utf8), headers: [:])
        _ = await retry.save(url: "/x", body: Data("outra".utf8), headers: [:])
        await retry.dispose()
        clock.advance(90_000)
        await start(retry)
        let sent = await wait { await self.server.arrived == ["outra"] }
        try await Task.sleep(nanoseconds: 20_000_000)
        let arrived = await server.arrived
        XCTAssertTrue(sent)
        XCTAssertEqual(arrived, ["outra"], "the first send is still on its way")

        await retry.remove(reservation ?? "")
        let disk = await onDisk()
        XCTAssertEqual(disk, [])
        await retry.dispose()
    }

    /// Five `fullReset()` in a row, and the monitors they cancelled still have something to say.
    func testALateNoticeOfACancelledMonitorChangesNothing() {
        let old = (0..<5).map { _ -> NWPathMonitor? in
            let monitor = NetworkMonitor.shared.monitor
            measureOnline()
            return monitor
        }
        var notices = 0
        NetworkMonitor.shared.addListener { _ in notices += 1 }
        for monitor in old { NetworkMonitor.shared.pathChanged(.unsatisfied, from: monitor) }
        XCTAssertTrue(NetworkMonitor.shared.isOnline())
        XCTAssertFalse(old.contains { $0 === NetworkMonitor.shared.monitor })
        XCTAssertEqual(notices, 0)
    }

    func testDeleteUserDataDiscardsWhatWaitsForTheStart() async throws {
        let server = self.server
        let batcher = EventBatcher()
        batcher.enqueue(name: "transaction", properties: ["tx_id": AnyCodable("apagada")], priority: .critical)
        batcher.beginErasure()
        batcher.enqueue(name: "transaction", properties: ["tx_id": AnyCodable("depois")], priority: .critical)
        batcher.initialize(post: { _, body, _, _ in _ = await server.answer(body) }, contextProvider: { IngestContext() })
        let sent = await wait { await !self.server.arrived.isEmpty }
        try await Task.sleep(nanoseconds: 50_000_000)
        let arrived = await server.arrived
        XCTAssertTrue(sent)
        XCTAssertEqual(arrived.count, 1)
        XCTAssertTrue(arrived[0].contains("depois"))
    }
}
