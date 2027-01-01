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
        var row: String { "\(id)|\(line)" }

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
            let number: Int, retry: Bool, seen: Seen
            let resume: (Reply) -> Void
            init(number: Int, retry: Bool, seen: Seen, resume: @escaping (Reply) -> Void) {
                self.number = number
                self.retry = retry
                self.seen = seen
                self.resume = resume
            }
        }
        private let lock = NSLock()
        private var waiting: [Post] = []
        private var pauses: [() -> Void] = []
        private var reads = 0, count = 0, entered = 0, returned = 0
        private var now = 1_900_000_000_000.0

        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var posts: [Post] { locked { waiting } }
        var pauseCount: Int { locked { pauses.count } }
        var clockReads: Int { locked { reads } }
        func readClock() -> Double { locked { reads += 1; return now } }
        func advance(_ ms: Double) { locked { now += ms } }
        func bury() { locked { waiting = []; pauses = []; returned = entered } }
        /// Requests the batcher handed over, and how many of them have not ended.
        var handed: (all: Int, open: Int) { locked { (entered, entered - returned) } }
        func hand(_ send: () async -> Void) async {
            locked { entered += 1 }
            await send()
            locked { returned += 1 }
        }

        func send(_ body: Data, retry: Bool) async -> Reply {
            let seen = Seen(body)
            return await withUnsafeContinuation { continuation in
                locked {
                    count += 1
                    waiting.append(Post(number: count, retry: retry, seen: seen) { continuation.resume(returning: $0) })
                }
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
        struct Transaction { let tx: String, product: String, trial: Bool, verified: Bool; var isPriced = true }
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

    /// The server, by its own rules: an event id counts once, a sale without a price is refused, and a
    /// second event of the same transaction would move the sale to another person.
    private struct Server {
        private(set) var sales: [String: String] = [:]
        private var claimed: Set<String> = []
        mutating func accept(_ seen: Seen, isSale: Bool) -> String? {
            guard isSale, claimed.insert(seen.id).inserted else { return nil }
            if let line = sales[seen.tx] { return "COUNTED TWICE \(line) and \(seen.line)" }
            sales[seen.tx] = seen.line
            return nil
        }
    }

    /// What the SDK printed, which is where a loss has to appear.
    private final class Printed {
        private let path = NSTemporaryDirectory() + "sorteio-\(UUID().uuidString).txt"
        private let real = dup(STDOUT_FILENO)
        init() {
            fflush(stdout)
            let file = Darwin.open(path, O_CREAT | O_RDWR | O_APPEND, 0o600)
            dup2(file, STDOUT_FILENO)
            close(file)
        }
        func take() -> [Substring] {
            fflush(stdout)
            defer { truncate(path, 0) }
            return ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n")
        }
        func stop() {
            fflush(stdout)
            dup2(real, STDOUT_FILENO)
            close(real)
            unlink(path)
        }
    }

    // MARK: - The slow account

    /// What must be true by the rules of 2.11.3. A sale leaves with a 2xx and with nothing else: 400 and
    /// 422 put it aside, any other answer brings it back every 5 minutes, and it is the last to go when
    /// the 50 places are taken. Any other event has two retries, and a 4xx stops it on the disk. A send
    /// that crossed a `fullReset()` or a network loss spends no attempt.
    private struct Ledger {
        /// `event` is the id a transaction of the store always gets; nil for an id that is drawn.
        struct Fact { let isSale: Bool, isPriced: Bool, event: String? }
        struct Item {
            let report: Int
            var attempts = 0
            var nextAt: Double
            var inFlight = false
            var dead = false
            var refused: Int?
            /// A validation of 2.11.2 that nobody can price.
            var unpriced = false
            var isAside: Bool { refused != nil || unpriced }
        }
        enum FirstSend: Equatable { case posting(Int), paused }
        enum Delivery { case sent, held, dropped }

        var now = 1_900_000_000_000.0
        var clockReads = 0
        var handed = 0
        var online = true, measuring = false, queueOn = false, batcherOn = false
        var facts: [Fact] = []
        var held: [Int] = []
        var queue: [Item] = []
        var first: [Int: FirstSend] = [:]
        /// Reports of the pass in progress; the first one is on the wire.
        var pass: [Int] = []
        var passTrigger = ""
        var crossed = false
        /// Why a report may have no trace any more.
        var gone: [Int: String] = [:]
        /// First sends the erase found on their way: the answer may still come, another attempt may not.
        var stopped: Set<Int> = []
        /// Transactions the store still waits for, and the reports of `IAPService` that close them.
        var open: Set<String> = []
        var closes: [Int: String] = [:]
        var dying: String?
        var reachedFinish = false

        var reachable: Bool { measuring && online }
        func index(_ report: Int) -> Int? { queue.firstIndex { $0.report == report } }
        func isSale(_ report: Int) -> Bool { facts[report].isSale }

        /// The same purchase is on the disk, with its price, and will leave from there.
        func isRepeated(_ report: Int) -> Bool {
            guard let event = facts[report].event else { return false }
            return queue.contains { !$0.dead && facts[$0.report].event == event && facts[$0.report].isPriced }
        }

        /// The store closes the purchase when the first send ends, if the sale is anywhere safe.
        mutating func close(_ report: Int, safe: Bool) {
            guard let tx = closes.removeValue(forKey: report), safe else { return }
            if tx == dying { reachedFinish = true } else { open.remove(tx) }
        }

        mutating func reserve(_ report: Int) {
            clockReads += 1
            first[report] = .posting(1)
            let waiting = queue.filter { !$0.isAside }
            if waiting.count >= 50 {
                let others = waiting.filter { !isSale($0.report) }
                let victim = others.first { $0.dead } ?? others.first { !$0.inFlight } ?? others.first ?? (isSale(report) ? waiting[0] : nil)
                guard let victim = victim else {
                    gone[report] = "evento sem lugar"
                    return
                }
                gone[victim.report] = isSale(victim.report) ? "teto da fila" : "evento no teto"
                queue.removeAll { $0.report == victim.report }
            }
            queue.append(Item(report: report, nextAt: now + 60_000, inFlight: true))
        }

        /// Reports released together reach the disk in any order. `kept` is what the disk has, in order;
        /// which sales stay, and how many events, does not depend on it.
        mutating func release(_ leaving: [Int], kept: [Int]) -> String? {
            clockReads += leaving.count
            for report in leaving { first[report] = .posting(1) }
            let aside = Set(queue.filter(\.isAside).map(\.report))
            let all = queue.filter { !$0.isAside }.map(\.report) + leaving
            let sales = all.filter(isSale), others = all.filter { !isSale($0) }
            let keptNow = kept.filter { !aside.contains($0) }
            let salesKept = keptNow.filter(isSale), salesLost = sales.filter { !kept.contains($0) }, waited = sales.filter { !leaving.contains($0) }
            guard salesLost.count == max(0, sales.count - 50), Array(salesLost.prefix(waited.count)) == Array(waited.prefix(salesLost.count)) else {
                return "the release lost the sales \(salesLost), and \(waited) were there before"
            }
            let othersKept = keptNow.filter { !isSale($0) }
            guard othersKept.count == min(others.count, 50 - salesKept.count) else { return "the release kept \(othersKept.count) events" }
            if leaving.contains(where: { !isSale($0) && !kept.contains($0) }), queue.contains(where: { !$0.isAside && !isSale($0.report) && !$0.inFlight && kept.contains($0.report) }) {
                return "an event in flight left before an idle one"
            }
            for report in all where !kept.contains(report) { gone[report] = isSale(report) ? "teto da fila" : "evento no teto" }
            queue = kept.compactMap { report in queue.first { $0.report == report } ?? Item(report: report, nextAt: now + 60_000, inFlight: true) }
            return nil
        }

        mutating func deliver(_ report: Int) -> Delivery {
            if batcherOn {
                handed += 1
                if isRepeated(report) {
                    gone[report] = "repetida"
                    return .dropped
                }
                reserve(report)
                return .sent
            }
            if let event = facts[report].event, held.contains(where: { facts[$0].event == event }) {
                gone[report] = "repetida"
                return .dropped
            }
            if held.count >= 50 {
                guard let victim = held.firstIndex(where: { !isSale($0) }) ?? (isSale(report) ? 0 : nil) else {
                    gone[report] = "evento no teto da espera"
                    return .dropped
                }
                let lost = held.remove(at: victim)
                gone[lost] = isSale(lost) ? "teto da espera" : "evento no teto da espera"
            }
            held.append(report)
            return .held
        }

        private func isDue(_ item: Item) -> Bool {
            !item.inFlight && !item.dead && (item.nextAt <= now || (isSale(item.report) && item.nextAt > now + 300_000))
        }

        mutating func process(_ trigger: String) {
            guard queueOn, reachable, pass.isEmpty else { return }
            clockReads += 1
            pass = queue.filter(isDue).map(\.report)
            passTrigger = trigger
            crossed = false
        }

        /// A 4xx that ends the matter: for a sale, only 400 and 422.
        private func isFinal(_ status: Int, _ report: Int) -> Bool {
            (isSale(report) ? [400, 422] : [400, 401, 404, 422]).contains(status)
        }

        private mutating func refuse(_ index: Int, _ status: Int) {
            queue[index].dead = true
            queue[index].inFlight = false
            guard isSale(queue[index].report) else { return }
            queue[index].refused = status
            let refused = queue.filter { $0.refused != nil }
            if refused.count > 50 {
                gone[refused[0].report] = "teto das recusadas"
                queue.removeAll { $0.report == refused[0].report }
            }
        }

        mutating func answerRetry(_ reply: Reply) {
            let report = pass.removeFirst()
            if let index = index(report) {
                if reply.status == 200 {
                    queue.remove(at: index)
                } else if isFinal(reply.status, report) {
                    refuse(index, reply.status)
                } else if !crossed, reachable {
                    queue[index].attempts += 1
                    if queue[index].attempts == 2, !isSale(report) {
                        queue.remove(at: index)
                        gone[report] = "evento desistiu"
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

        mutating func answerFirst(_ report: Int, _ reply: Reply) {
            guard case .posting(let attempt)? = first[report] else { return }
            let isOver = reply.status == 200 || [400, 401, 404, 422].contains(reply.status)
            if !isOver, attempt == 1 {
                first[report] = .paused
                return
            }
            first[report] = nil
            if let index = index(report) {
                if reply.status == 200 {
                    queue.remove(at: index)
                } else if isFinal(reply.status, report) {
                    refuse(index, reply.status)
                } else {
                    clockReads += 1
                    queue[index].inFlight = false
                    queue[index].nextAt = now + 60_000
                }
            }
            close(report, safe: reply.status == 200 || isFinal(reply.status, report) || index(report) != nil || stopped.contains(report))
        }

        mutating func fullReset() {
            queueOn = false
            batcherOn = false
            measuring = false
            if !pass.isEmpty { crossed = true }
        }

        mutating func erase() {
            for report in held + queue.map(\.report) { gone[report] = "apagada" }
            stopped.formUnion(first.keys)
            held = []
            queue = []
        }

        mutating func kill() {
            for report in held { gone[report] = "morto antes de iniciar" }
            for report in first.keys where index(report) == nil { gone[report] = gone[report] ?? "morto sem reserva" }
            held = []
            first = [:]
            closes = [:]
            dying = nil
            reachedFinish = false
            pass = []
            for index in queue.indices { queue[index].inFlight = false }
            fullReset()
        }
    }

    // MARK: - One launch of the app

    private final class App {
        let batcher = EventBatcher()
        /// The one of the store's listener, which starts with `initialize()`.
        var emitter: TransactionEmitter?
        /// The one an app creates by itself, which exists before `initialize()`.
        let service = IAPService(apiClient: PurchaseQueueLotteryTests.api)
        var loaded: String?
        /// The identity is read from the disk by `initialize()`: until then there is nobody.
        var isIdentified = false
        private let person: () -> String
        init(person: @escaping () -> String) {
            self.person = person
            service.setTransactionEmitter(makeEmitter())
        }
        func makeEmitter() -> TransactionEmitter {
            TransactionEmitter(
                batcher: batcher,
                // Loaded some time ago: the price of the sale is the one the store charged.
                productProvider: { [unowned self] in $0 == self.loaded ? TestFactories.makeProduct(productId: $0, priceValue: 1.23, currency: "GBP") : nil },
                distinctIdProvider: { [unowned self] in self.isIdentified ? self.person() : "" }
            )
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
        /// One notice of something the store or the app did. The same purchase may have more than one.
        struct Report {
            let kind: String, tx: String, product: String, isPriced: Bool
            /// Nil: the one of the next start.
            var person: String?
            let before: Double
            var after = 0.0
            var eventId: String?
            var row: String { "\(eventId ?? "?")|\(line)" }
            var line: String {
                let price: String
                if !isPriced || kind == "canceled" || kind == "evento" {
                    price = "-|-"
                } else {
                    let (amount, currency) = PurchaseQueueLotteryTests.products[product]!
                    price = "\(NSNumber(value: kind == "trial_started" ? 0 : amount))|\(currency)"
                }
                return "\(tx)|\(kind)|\(product)|\(price)|\(person ?? "?")"
            }
        }

        var random: SplitMix
        let wire = Wire()
        let store = Store()
        let defaults: UserDefaults
        let printed: Printed
        let key = PaywalloConstants.pendingRetryKey
        var ledger = Ledger()
        var server = Server()
        lazy var app = makeApp()
        var user = 1
        var reports: [Report] = []
        /// Which report each first send on the wire carries.
        var bound: [Int: Int] = [:]
        var pauseOrder: [Int] = []
        var accepted: [Int: Int] = [:]
        var mayRepeat: Set<Int> = []
        var erased: Set<String> = []
        /// On the wire when `deleteUserData()` ran, so already out.
        var outBeforeErase: Set<Int> = []
        var failedStarts = 0
        var clockIsBack = false
        var seen: Set<String> = []
        var trace: [String] = []
        var error: String?
        var stoppedInThePause = 0
        private var refusedOnce: Set<Int> = []
        private var parsed: (raw: String, rows: [String], order: [String], places: [String]) = ("", [], [], [])
        private var bodies: [String: String] = [:]

        init(seed: UInt64, defaults: UserDefaults, printed: Printed) {
            random = SplitMix(state: seed)
            self.defaults = defaults
            self.printed = printed
        }

        private var person: String { "user\(user)" }
        private func makeApp() -> App { App(person: { [unowned self] in self.person }) }
        func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
        private func nextTx() -> String { "\(2_000_000_000_000_000 + reports.count + store.all.count * 1_000_000)" }

        /// The 64 bits of the number of the store, written by hand.
        private static func event(_ tx: String) -> String {
            let hex = Array(String(UInt64(tx)! | 1 << 63, radix: 16))
            let first = String(Int(String(hex[0]), radix: 16)! - 8, radix: 16)
            return "70617977-616c-400\(first)-8\(String(hex[1...3]))-\(String(hex[4...]))"
        }

        private func add(_ kind: String, _ tx: String, _ product: String, person: String?, isPriced: Bool = true, fromStore: Bool) -> Int {
            let isSale = ["completed", "renewed", "trial_started"].contains(kind)
            reports.append(Report(kind: kind, tx: tx, product: product, isPriced: isPriced, person: person, before: (Date().timeIntervalSince1970 * 1000).rounded(.down)))
            ledger.facts.append(.init(isSale: isSale, isPriced: isPriced, event: isSale && fromStore ? Self.event(tx) : nil))
            return reports.count - 1
        }

        // MARK: Comparing

        /// `places` is `order` telling a refused sale from the same one waiting.
        private func disk() -> (rows: [String], order: [String], places: [String]) {
            let raw = defaults.string(forKey: key) ?? "[]"
            if raw == parsed.raw { return (parsed.rows, parsed.order, parsed.places) }
            let items = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]) ?? []
            var order: [String] = [], places: [String] = []
            let rows = items.map { item -> String in
                let body = item["body"] as? String ?? ""
                let event: String
                if item["url"] as? String == PurchaseQueueLotteryTests.oldRoute {
                    event = "\(item["id"] ?? "?")|unpriced"
                } else {
                    event = bodies[body] ?? Seen(Data(base64Encoded: body) ?? Data()).row
                    bodies[body] = event
                }
                order.append(event)
                places.append(event + (item["refusedStatus"] == nil ? "" : "|refused"))
                return "\(event) attempts=\(item["attempts"] ?? "?") nextAt=\((item["nextAt"] as? NSNumber)?.int64Value ?? -1) dead=\(item["deadLetter"] as? Bool ?? false) refused=\(item["refusedStatus"] ?? "-")"
            }
            parsed = (raw, rows.sorted(), order, places)
            return (parsed.rows, order, places)
        }

        private func row(_ item: Ledger.Item) -> String {
            item.unpriced ? "\(reports[item.report].eventId!)|unpriced" : reports[item.report].row
        }

        private func difference() -> String? {
            let disk = disk(), onDisk = Set(disk.order)
            // First what may never happen, straight from the disk, the store and the server.
            for (index, report) in reports.enumerated() where ledger.gone[index] == nil && !ledger.held.contains(index) {
                if accepted[index] == nil, !onDisk.contains(report.row), !onDisk.contains("\(report.eventId ?? "?")|unpriced") { return "LOST \(report.row)" }
            }
            for (tx, line) in server.sales where !reports.contains(where: { $0.tx == tx && $0.line == line }) { return "the server has \(line)" }
            for post in wire.posts where erased.contains(post.seen.row) && !outBeforeErase.contains(post.number) { return "sent after deleteUserData(): \(post.seen.line)" }

            let rows = ledger.queue.map { "\(row($0)) attempts=\($0.attempts) nextAt=\(Int64($0.nextAt)) dead=\($0.dead) refused=\($0.refused.map(String.init) ?? "-")" }.sorted()
            if disk.rows != rows {
                return "disk has \(Set(disk.rows).subtracting(rows).sorted()), should have \(Set(rows).subtracting(disk.rows).sorted())"
            }
            if disk.order != ledger.queue.map(row) { return "the disk is in another order" }
            var posting = ledger.first.compactMap { $0.value == .paused ? nil : "first \(reports[$0.key].row)" }
            if let retry = ledger.pass.first { posting.append("retry \(reports[retry].row)") }
            let open = ledger.open.union(store.all.filter { !$0.verified }.map(\.tx))
            if store.open != open { return "unfinished in the store \(store.open.sorted()), should be \(open.sorted())" }
            let posts = wire.posts.map { "\($0.retry ? "retry" : "first") \($0.seen.row)" }.sorted()
            if posts != posting.sorted() { return "on the wire \(posts), should be \(posting.sorted())" }
            if wire.pauseCount != pauseOrder.count { return "\(wire.pauseCount) pauses, should be \(pauseOrder.count)" }
            if wire.handed != (ledger.handed, ledger.first.count) { return "the batcher handed over \(wire.handed), should be \((ledger.handed, ledger.first.count))" }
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

        private func unbound() -> [Wire.Post] { wire.posts.filter { !$0.retry && bound[$0.number] == nil } }

        /// Ties reports that just left to the event id each one got, and checks what went out.
        private func bind(_ waiting: [Int], held: Bool) async {
            var left = waiting
            guard await wait(until: { self.unbound().count >= left.count }) else {
                error = error ?? "after \(trace.last ?? "?"): \(left.map { reports[$0].line }) did not leave"
                return
            }
            for post in unbound() {
                let fits = left.first {
                    reports[$0].line == post.seen.line && post.seen.ts >= reports[$0].before && (!held || post.seen.ts <= reports[$0].after)
                }
                guard let report = fits else {
                    error = error ?? "not expected, or with another time: \(post.seen.row) \(post.seen.ts); waiting for \(left.map { reports[$0].line })"
                    return
                }
                left.removeAll { $0 == report }
                if let event = ledger.facts[report].event, event != post.seen.id { error = error ?? "the store's transaction left as \(post.seen.id), should be \(event)" }
                reports[report].eventId = post.seen.id
                bound[post.number] = report
            }
        }

        /// What the ledger says of a report that was just made, followed on the wire.
        private func follow(_ report: Int, _ action: String) async {
            reports[report].after = Date().timeIntervalSince1970 * 1000
            if ledger.queue.filter({ !$0.isAside }).count >= 50, ledger.batcherOn { seen.insert("fila cheia") }
            switch ledger.deliver(report) {
            case .sent: await bind([report], held: false)
            case .held: seen.insert(app.emitter == nil ? "venda antes de iniciar" : "venda entre fullReset e o início")
            case .dropped: if ledger.gone[report] == "repetida" { seen.insert("a mesma compra de novo, com ela na fila") }
            }
            // Nothing left now: the copy on the disk is as good, and one in memory is not.
            if ledger.first[report] == nil { ledger.close(report, safe: ledger.batcherOn) }
            if ledger.held.count == 50, ledger.gone.values.contains("teto da espera") { seen.insert("51 à espera do início") }
            await check(action)
        }

        private func product() -> String { PurchaseQueueLotteryTests.products.keys.sorted().randomElement(using: &random)! }

        func sale() async {
            var kinds = ["superwall", "superwall", "superwall sem prioridade", "compra", "compra", "teste grátis"]
            if app.emitter != nil { kinds += ["renovação sem produto em memória", "renovação com produto em memória", "renovação sem preço", "reembolso", "cancelamento"] }
            let kind = kinds.randomElement(using: &random)!
            switch kind {
            case "compra", "teste grátis": await buy(trial: kind == "teste grátis")
            case "superwall", "superwall sem prioridade": await superwall(priority: kind == "superwall" ? .critical : .normal)
            default:
                seen.insert(kind)
                let type = ["reembolso": "refunded", "cancelamento": "canceled"][kind] ?? "renewed"
                await notice(type, nextTx(), product(), isPriced: kind != "renovação sem preço", isLoaded: kind == "renovação com produto em memória")
            }
        }

        /// The Superwall bridge, or the app itself.
        private func superwall(priority: EventPriority) async {
            seen.insert(priority == .critical ? "superwall" : "venda sem prioridade")
            let tx = nextTx(), product = product(), (amount, currency) = PurchaseQueueLotteryTests.products[product]!
            let report = add("completed", tx, product, person: app.isIdentified ? person : nil, fromStore: false)
            app.batcher.enqueue(name: "transaction", properties: [
                "type": AnyCodable("completed"), "transaction_id": AnyCodable(tx), "product_id": AnyCodable(product),
                "amount": AnyCodable(amount), "currency": AnyCodable(currency),
            ], priority: priority)
            await follow(report, "sale \(tx) by Superwall")
        }

        /// A critical event that is not a sale.
        func event() async {
            seen.insert("evento que não é venda")
            let tx = nextTx(), report = add("evento", tx, "-", person: ledger.batcherOn ? person : nil, fromStore: false)
            app.batcher.enqueue(name: "lifecycle", properties: ["type": AnyCodable("evento"), "tx_id": AnyCodable(tx)], priority: .critical)
            await follow(report, "event \(tx)")
        }

        /// What `Transaction.updates` brings, with the price that comes inside the transaction.
        private func notice(_ type: String, _ tx: String, _ product: String, isPriced: Bool = true, isLoaded: Bool = false) async {
            guard app.emitter != nil else { return }
            app.loaded = isLoaded ? product : nil
            let (amount, currency) = PurchaseQueueLotteryTests.products[product]!
            let isSale = type == "renewed" || type == "trial_started", store = self.store
            let report = add(type, tx, product, person: isSale || ledger.batcherOn ? person : nil, isPriced: isPriced, fromStore: true)
            // One the app already closed comes back only because the story says so.
            if isSale, !store.all.contains(where: { $0.tx == tx }) {
                store.sell(.init(tx: tx, product: product, trial: false, verified: true, isPriced: isPriced))
                ledger.open.insert(tx)
            }
            let service = app.service
            let update = TransactionUpdate(
                transactionId: tx, productId: product, updateType: TransactionUpdateType(rawValue: isSale ? "renewed" : type)!, transactionDate: Date(),
                price: StorePrice(amount: isPriced ? Decimal(string: "\(amount)") : nil, currency: isPriced ? currency : nil, isFreeTrial: type == "trial_started"),
                finish: { await store.finish(tx) }
            )
            if let ticket = service.report(update) { Task { await service.close(update, ticket) } }
            if isSale { ledger.closes[report] = tx }
            await follow(report, "\(type) \(tx)")
        }

        func repeatTheLastNotice() async {
            guard let last = reports.last(where: { ["renewed", "refunded", "canceled"].contains($0.kind) && !$0.tx.hasPrefix("3") }), app.emitter != nil else { return }
            seen.insert("aviso repetido")
            await notice(last.kind, last.tx, last.product, isPriced: last.isPriced)
        }

        /// `IAPService.purchase()` from the sheet on: the store sells, and Apple verifies.
        private func buy(trial: Bool) async {
            let tx = nextTx(), product = product(), (amount, currency) = PurchaseQueueLotteryTests.products[product]!
            app.loaded = chance(50) ? product : nil
            seen.insert(trial ? "teste grátis" : "compra pelo IAPService \(app.loaded == nil ? "sem" : "com") produto carregado")
            var buyer = app.isIdentified ? person : nil
            if chance(25) {
                seen.insert("troca de usuário com a folha da loja aberta")
                switch Int.random(in: 0..<4, using: &random) {
                case 0: await fullReset()
                case 1:
                    await deleteUserData()
                    buyer = nil
                default: await reset()
                }
            }
            let service = app.service, store = self.store, erasures = UserDataErasure.count, sentBuyer = buyer
            store.sell(.init(tx: tx, product: product, trial: trial, verified: true))
            ledger.open.insert(tx)
            let settling = Task {
                await UserDataErasure.asked.withValue(erasures) {
                    await service.settle(
                        purchase: Self.purchase(tx, product),
                        price: StorePrice(amount: trial ? 0 : Decimal(string: "\(amount)"), currency: currency, isFreeTrial: trial),
                        buyer: sentBuyer, paywallId: nil, variantId: nil
                    ) { await store.finish(tx) }
                }
            }
            guard app.isIdentified else {
                seen.insert("compra sem pessoa ainda")
                await settling.value
                return await check("purchase \(tx) with nobody identified")
            }
            let report = add(trial ? "trial_started" : "completed", tx, product, person: buyer ?? person, fromStore: true)
            // In memory until the start, the transaction stays open.
            if ledger.batcherOn { ledger.closes[report] = tx } else { await settling.value }
            await follow(report, "sale \(tx) by IAPService")
        }

        private static func purchase(_ tx: String, _ product: String) -> Purchase {
            Purchase(productId: product, transactionId: tx, transactionDate: 0, receipt: "jws", platform: .ios)
        }

        /// The store sold, and Apple could not verify it.
        func unverifiedPurchase() async {
            seen.insert("compra não verificada")
            let tx = "falsa\(store.all.count)"
            store.sell(.init(tx: tx, product: "mensal", trial: false, verified: false))
            if (try? StoreKitManager.verified(VerificationResult.unverified(tx, .invalidSignature))) != nil { error = error ?? "\(tx) passed as verified" }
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
            await buy(trial: chance(20))
            guard error == nil, let (report, tx) = ledger.closes.max(by: { $0.key < $1.key }), ledger.first[report] != nil else { return }
            seen.insert("morte entre emitir e fechar")
            store.dieAt(tx)
            ledger.dying = tx
            while error == nil, let step = ledger.first[report] {
                if step == .paused {
                    await endPause(pauseOrder.firstIndex(of: report)!)
                } else if let post = wire.posts.first(where: { bound[$0.number] == report }) {
                    await answer(post, aReply())
                }
            }
            if error == nil, ledger.reachedFinish, !(await wait { self.store.isDying }) { error = "\(tx) never got to be finished" }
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
            if failedStarts > 0 { seen.insert("início que falha") }
            failedStarts = 0
            if ledger.crossed { seen.insert("início antes da resposta") }
            let wire = self.wire
            measure()
            await PendingRetry.shared.initialize { _, body, _ in
                let reply = await wire.send(body, retry: true)
                return (ok: reply.status == 200, status: reply.status)
            }
            ledger.queueOn = true
            ledger.process("pela abertura")
            await check("start of the queue")
            app.isIdentified = true
            if chance(20) { await sale() }
            // The app may have called `fullReset()` in there.
            guard ledger.queueOn else { return await start() }

            let deps = QueueDeps(getAppKey: { "pk_test" }, isDebug: { false }, post: { _, body, _ in
                let reply = await wire.send(body, retry: false)
                if reply.status == 0 { throw URLError(.networkConnectionLost) }
                return HttpResponse<Data>(ok: reply.status == 200, status: reply.status, data: Data(), headers: [:])
            })
            let released = ledger.held
            ledger.held = []
            ledger.handed += released.count
            ledger.batcherOn = true
            for report in released where reports[report].person == nil { reports[report].person = person }
            let leaving = released.filter { !ledger.isRepeated($0) }
            for report in released where !leaving.contains(report) { ledger.gone[report] = "repetida" }
            app.batcher.initialize(
                post: { url, body, label, priority in
                    await wire.hand { await postWithQueue(deps: deps, url: url, payload: body, label: label, priority: priority) }
                },
                contextProvider: { IngestContext() },
                distinctIdProvider: { [unowned self] in self.person }
            )
            trace.append("release of \(released.count)")
            await bind(leaving, held: true)
            if error == nil {
                // Two notices of the same transaction look the same on the disk. The older one left first.
                var left = ledger.queue.map { ($0.report, row($0) + ($0.refused == nil ? "" : "|refused")) } + leaving.map { ($0, reports[$0].row) }
                error = ledger.release(leaving, kept: disk().places.reversed().compactMap { row in
                    left.lastIndex { $0.1 == row }.map { left.remove(at: $0).0 }
                }.reversed())
            }
            let isFirst = app.emitter == nil
            if isFirst { app.emitter = app.makeEmitter() }
            await check("start of the batcher")
            // `Transaction.updates` brings back what the app did not finish: once per launch, and maybe
            // again when `initialize()` starts to listen anew.
            guard isFirst || chance(50) else { return }
            for tx in ledger.open.sorted() where error == nil {
                guard let sold = store.all.first(where: { $0.tx == tx }) else { continue }
                seen.insert("a loja entrega de novo o que não foi fechado")
                await notice(sold.trial ? "trial_started" : "renewed", tx, sold.product, isPriced: sold.isPriced)
            }
        }

        func reset() async {
            seen.insert("reset")
            user += 1
            await check("reset")
        }

        func fullReset() async {
            seen.insert("fullReset")
            if !ledger.first.isEmpty { seen.insert("fullReset no primeiro envio") }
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
            if ledger.queue.contains(where: { $0.refused != nil }) { seen.insert("deleteUserData com venda recusada") }
            if ledger.first.values.contains(.paused) { seen.insert("deleteUserData entre duas tentativas") }
            app.batcher.beginErasure()
            await PendingRetry.shared.clear()
            outBeforeErase = Set(wire.posts.map(\.number))
            for report in ledger.queue.map(\.report) + ledger.first.keys + ledger.pass { erased.insert(reports[report].row) }
            ledger.erase()
            user += 1
            await check("deleteUserData")
        }

        private func accept(_ seen: Seen, _ report: Int) {
            accepted[report, default: 0] += 1
            if let wrong = server.accept(seen, isSale: ledger.isSale(report)) { error = error ?? wrong }
        }

        /// The process dies. The server may have accepted what was on the wire.
        func kill() async {
            seen.insert("app morto e reaberto")
            if !ledger.held.isEmpty { seen.insert("app morto com venda à espera do início") }
            for post in wire.posts where chance(50) {
                guard let report = post.retry ? ledger.pass.first : bound[post.number], !ledger.isSale(report) || reports[report].isPriced else { continue }
                accept(post.seen, report)
                mayRepeat.insert(report)
            }
            wire.bury()
            store.dieAt(nil)
            pauseOrder = []
            ledger.kill()
            failedStarts = 0
            app = makeApp()
            await PendingRetry.shared.relaunchForTesting(storage: NativeStorage(service: "sorteio", defaults: defaults))
            NetworkMonitor.shared.dispose()
            RetryCircuitBreaker.shared.reset()
            await check("kill")
        }

        func advance(_ ms: Double) async {
            if ms < 0 {
                seen.insert("relógio atrasado")
                clockIsBack = true
            }
            wire.advance(ms)
            ledger.now += ms
            if ledger.queueOn {
                Task { await PendingRetry.shared.process() }
                ledger.process("pelo relógio")
            }
            await check("\(ms < 0 ? "" : "+")\(Int(ms / 1_000)) s")
        }

        private static let answers = [200, 200, 200, 200, 400, 401, 404, 422, 429, 503, 0, -1]

        func aReply(_ statuses: [Int] = Story.answers) -> Reply {
            var status = statuses.randomElement(using: &random)!
            if !ledger.online, status > 0 { status = [0, -1].randomElement(using: &random)! }
            seen.insert([0: "queda", -1: "resposta perdida"][status] ?? "resposta \(status)")
            return status == -1 ? Reply(0, accepted: true) : Reply(status)
        }

        func answer(_ post: Wire.Post, _ wanted: Reply) async {
            guard let report = post.retry ? ledger.pass.first : bound[post.number] else {
                error = error ?? "nobody knows \(post.seen.row)"
                return
            }
            var reply = wanted
            // The server has no use for a sale without a price.
            if ledger.isSale(report), !reports[report].isPriced, reply.accepted { reply = reply.status == 200 ? Reply(400) : Reply(0, accepted: false) }
            if reply.accepted {
                if accepted[report] != nil, !mayRepeat.contains(report) { error = error ?? "ACCEPTED TWICE \(post.seen.line)" }
                accept(post.seen, report)
                if reply.status != 200 { mayRepeat.insert(report) }
            }
            let attempts = ledger.index(report).map { ledger.queue[$0].attempts } ?? 0
            if post.retry {
                if ledger.crossed, !ledger.queueOn { seen.insert("início depois da resposta") }
                ledger.answerRetry(reply)
                if attempts >= 2, ledger.isSale(report) { seen.insert("venda além do segundo reenvio") }
            } else {
                ledger.answerFirst(report, reply)
                if ledger.first[report] == .paused { pauseOrder.append(report) }
            }
            if let index = ledger.index(report), ledger.queue[index].refused != nil { refusedOnce.insert(report) }
            wire.answer(post, reply)
            await check("answer \(reply.status)\(reply.accepted && reply.status == 0 ? " lost" : "") to \(post.retry ? "retry" : "first") \(post.seen.tx)")
        }

        func endPause(_ index: Int) async {
            let report = pauseOrder.remove(at: index), isStopped = ledger.stopped.contains(report)
            ledger.first[report] = isStopped ? nil : .posting(2)
            if isStopped { ledger.close(report, safe: true) }
            wire.endPause(index)
            if isStopped {
                stoppedInThePause += 1
                // Time for an attempt that must not come to reach the wire.
                for _ in 0..<50 { await Task.yield() }
            } else if await wait(until: { !self.unbound().isEmpty }), let post = unbound().first {
                bound[post.number] = report
            }
            await check("\(isStopped ? "no " : "")second attempt of \(reports[report].tx)")
        }

        // MARK: Scenes

        func someAnswer() async {
            if !pauseOrder.isEmpty, chance(60) { return await endPause(Int.random(in: 0..<pauseOrder.count, using: &random)) }
            if let post = wire.posts.randomElement(using: &random) { await answer(post, aReply()) }
        }

        /// Answers everything in progress, including what each answer starts.
        func answerAll(_ statuses: [Int] = Story.answers) async {
            for _ in 0..<1_500 where error == nil {
                if let post = wire.posts.first { await answer(post, aReply(statuses)) } else if !pauseOrder.isEmpty { await endPause(0) } else { return }
            }
        }

        func noise() async {
            guard chance(40) else { return }
            switch Int.random(in: 0..<10, using: &random) {
            case 0...3: await someAnswer()
            case 4: await network(!ledger.online)
            case 5: await advance([30_000, 61_000, 301_000].randomElement(using: &random)!)
            case 6: await reset()
            case 7: await event()
            case 8: if !clockIsBack { await advance(-365 * 86_400_000) }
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
            await answerAll([401, 404, 429, 503, 0, -1])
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
                if chance(40) { for _ in 0..<3 { await answerAll([401, 404, 429, 503, 0]); await advance(301_000) } }
                await resetInTheMiddle()
            case 4, 5:
                await dueSales(resend: "rede")
                await resetInTheMiddle()
            case 6, 7:
                if chance(50) { await kill() } else { await fullReset() }
                if chance(20) { for _ in 0..<51 { if chance(85) { await superwall(priority: .critical) } else { await event() } } }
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
            if chance(30) { await repeatTheLastNotice() }
            if chance(15) { await unverifiedPurchase() }
            if chance(15) { await dieBeforeFinishing() }
            if chance(15) { await restore() }
            await noise()
        }

        /// What 2.11.2 left on the disk, and what each item has to be once 2.11.3 has read it.
        func fillTheDisk(_ count: Int, only: String?) async {
            var raw: [Any] = []
            let due = ledger.now + 299_000
            func put(_ id: String, _ url: String, _ body: Data, _ more: [String: Any] = [:]) {
                raw.append(["id": id, "url": url, "headers": ["X-App-Key": "pk_test"], "attempts": raw.count % 2, "body": body.base64EncodedString(),
                            "nextAt": due, "inFlight": raw.count % 5 == 0].merging(more) { $1 } as [String: Any])
            }
            func wait(_ report: Int, _ attempts: Int, _ nextAt: Double, dead: Bool = false, unpriced: Bool = false) {
                ledger.queue.append(.init(report: report, attempts: attempts, nextAt: nextAt, dead: dead, unpriced: unpriced))
            }
            func validation(_ tx: String, _ product: String, _ price: Double, _ currency: String, _ receipt: [String: Any]) -> Data {
                let signed = try! JSONSerialization.data(withJSONObject: receipt.merging(["purchaseDate": due - 400_000]) { a, _ in a }).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                return try! JSONSerialization.data(withJSONObject: [
                    "platform": "ios", "receipt_data": "e30.\(signed).c2ln", "product_id": product, "transaction_id": tx, "price_local": price,
                    "currency": currency, "country": "BR", "distinct_id": "user0",
                ] as [String: Any])
            }

            for n in 0..<count {
                let tx = "\(3_000_000_000_000_000 + n)", product = product(), (amount, currency) = PurchaseQueueLotteryTests.products[product]!
                let attempts = raw.count % 2
                let old = PurchaseQueueLotteryTests.oldRoute, batch = "/sdk/ingest/batch"
                let kind = only ?? ["venda", "venda", "venda morta", "validação", "validação de restore", "validação sem preço", "validação repetida", "validação de teste", "evento", "evento morto", "corrompido"]
                    .randomElement(using: &random)!
                let dead: [String: Any] = chance(50) ? ["deadLetter": true] : [:]
                switch kind {
                case "venda", "venda morta", "evento", "evento morto":
                    let isSale = kind.hasPrefix("venda"), isDead = kind.hasSuffix("morta") || kind.hasSuffix("morto")
                    let report = add(isSale ? "completed" : "evento", tx, isSale ? product : "-", person: "user0", fromStore: false)
                    reports[report].eventId = "event-\(tx)"
                    let payload: [String: Any] = isSale
                        ? ["type": "completed", "transaction_id": tx, "product_id": product, "amount": amount, "currency": currency]
                        : ["type": "evento", "tx_id": tx]
                    put("item\(n)", batch, try! JSONSerialization.data(withJSONObject: [
                        "context": ["distinct_id": "user0"], "events": [["id": "event-\(tx)", "ts": 1, "name": isSale ? "transaction" : "lifecycle", "payload": payload] as [String: Any]],
                    ] as [String: Any]), isDead ? ["deadLetter": true] : [:])
                    wait(report, attempts, isSale && isDead ? 0 : due, dead: isDead && !isSale)
                    if isSale, isDead { seen.insert("venda em deadLetter da regra antiga") }
                case "validação", "validação de teste":
                    let isTrial = kind == "validação de teste"
                    let report = add(isTrial ? "trial_started" : "completed", tx, product, person: "user0", fromStore: true)
                    reports[report].eventId = Self.event(tx)
                    var receipt: [String: Any] = kind == "validação" ? [:] : ["price": isTrial ? 0 : (amount * 1_000).rounded(), "currency": currency]
                    if isTrial { receipt["offerDiscountType"] = "FREE_TRIAL" }
                    put("item\(n)", old, validation(tx, product, amount, currency, receipt), dead)
                    wait(report, 0, 0)
                    seen.insert("item antigo de validate\(dead.isEmpty ? "" : " em deadLetter")")
                case "validação sem preço", "validação de restore":
                    let report = add("completed", tx, product, person: "user0", isPriced: false, fromStore: true)
                    reports[report].eventId = "item\(n)"
                    put("item\(n)", old, kind == "validação sem preço" ? validation(tx, product, 0, "USD", ["price": amount * 1_000, "currency": currency]) : validation(tx, product, amount, currency, ["purchaseDate": due - 90_000_000]), dead)
                    wait(report, attempts, due, dead: true, unpriced: true)
                    seen.insert("item antigo de validate sem preço ou de restore")
                case "validação repetida":
                    guard let same = ledger.queue.last(where: { !$0.unpriced && ledger.isSale($0.report) }).map({ reports[$0.report] }) else { continue }
                    let (amount, currency) = PurchaseQueueLotteryTests.products[same.product]!
                    put("item\(n)", old, validation(same.tx, same.product, amount, currency, [:]), dead)
                    seen.insert("item antigo de validate de venda já na fila")
                default:
                    raw.append(["id": "item\(n)", "body": n] as [String: Any])
                    seen.insert("item corrompido na fila")
                }
            }
            if let only = only { seen.insert("fila cheia, só \(only)") }
            let text = String(data: try! JSONSerialization.data(withJSONObject: raw), encoding: .utf8)
            for _ in 0..<(chance(30) ? 2 : 1) {
                // Twice: the app died before the disk took the conversion.
                defaults.set(text, forKey: key)
                await PendingRetry.shared.relaunchForTesting(storage: NativeStorage(service: "sorteio", defaults: defaults))
                await check("disk of 2.11.2 with \(count)")
            }
        }

        func run() async {
            let wire = self.wire
            _ = printed.take()
            PendingRetry.nowMs = { wire.readClock() }
            RetryTiming.sleep = { _ in await wire.pause() }
            defaults.removeObject(forKey: key)
            NetworkMonitor.shared.dispose()
            RetryCircuitBreaker.shared.reset()
            await PendingRetry.shared.relaunchForTesting(storage: NativeStorage(service: "sorteio", defaults: defaults))

            if chance(30) {
                await fillTheDisk(Int.random(in: 48...50, using: &random), only: ["venda", "evento", nil].randomElement(using: &random)!)
            } else if chance(70) {
                await fillTheDisk(Int.random(in: 3...8, using: &random), only: nil)
            }
            for _ in 0..<Int.random(in: 4...7, using: &random) where error == nil { await scene() }

            // The end every app hopes for: open, online and with a healthy server.
            if chance(50) { await kill() }
            await start()
            await network(true)
            for _ in 0..<4 where error == nil {
                await answerAll([200])
                await advance(366 * 86_400_000)
            }
            if error == nil, ledger.queue.contains(where: { !$0.dead }) { error = "still on the disk at the end: \(ledger.queue)" }
            if let asked = MockURLProtocol.capturedRequests.first { error = error ?? "IAPService asked for \(asked.url?.path ?? "?")" }

            // Every sale the rules let go, and every one the server refused, was printed without debug.
            let lines = printed.take()
            func wasPrinted(_ word: String, _ report: Int) -> Bool { lines.contains { $0.contains(word) && $0.contains(reports[report].tx) } }
            for (report, why) in ledger.gone where why.hasPrefix("teto") && !wasPrinted("PERDA", report) { error = error ?? "\(reports[report].line) left without a word (\(why))" }
            for report in refusedOnce where !wasPrinted("RECUSADA", report) { error = error ?? "\(reports[report].line) was refused without a word" }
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
        let printed = Printed()
        var appeared: [String: Int] = [:], wrong: [String: Int] = [:], gone: [String: Int] = [:]
        var stories = 0, handed = 0, errors = 0, stopped = 0
        for number in only.map({ $0...$0 }) ?? 0...(count - 1) {
            let story = Story(seed: seed &+ UInt64(number) &* 1_000_003, defaults: defaults, printed: printed)
            await story.run()
            stories += 1
            handed += story.reports.count
            stopped += story.stoppedInThePause
            for why in story.ledger.gone.values { gone[why, default: 0] += 1 }
            for situation in story.seen {
                appeared[situation, default: 0] += 1
                if story.error != nil { wrong[situation, default: 0] += 1 }
            }
            if only != nil { FileHandle.standardError.write(Data((story.trace.joined(separator: "\n") + "\n").utf8)) }
            if let error = story.error {
                errors += 1
                XCTFail("story \(number) of seed \(seed): \(error)\n  \(story.trace.suffix(25).joined(separator: " > "))")
                if errors == 3 { break }
            }
        }

        printed.stop()
        for (situation, times) in appeared.sorted(by: { $0.key < $1.key }) {
            print("situação: \(situation) | apareceu em \(times) de \(stories) | errou em \(wrong[situation] ?? 0)")
        }
        print("saída prevista pelas regras: \(gone.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")
        print("envio parado entre duas tentativas pelo deleteUserData: \(stopped)")
        print("total: historias=\(stories) avisos=\(handed) erros=\(errors) semente=\(seed)")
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
