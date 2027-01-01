import Foundation

/// Result of one delivery attempt: `ok` plus the HTTP status (0 when unknown).
public typealias PendingRetryPoster = @Sendable (String, Data, [String: String]) async -> (ok: Bool, status: Int)

public struct PendingItem: Codable, Sendable, Equatable {
    public let id: String
    public let url: String
    /// The complete, already-encoded request body. Stored as raw bytes and re-posted
    /// byte-for-byte — never decoded, merged, re-wrapped or batched with anything else.
    public let body: Data
    public let headers: [String: String]
    public var attempts: Int
    /// Epoch milliseconds.
    public var nextAt: Double
    /// True while this reservation's original POST is still in flight in THIS session —
    /// `process()` skips those so the write-ahead never races its own delivery.
    /// NEVER trusted across a restart: `load()` clears the flag, because an item persisted
    /// as in-flight means the app died mid-delivery, which is exactly the case the
    /// write-ahead exists to recover.
    public var inFlight: Bool?
    /// True once a definitive 4xx answered this item: it stops being retried (a retry
    /// cannot change the outcome), but the critical event does not vanish without a
    /// trace — it stays on disk until eviction or an explicit `remove()`.
    public var deadLetter: Bool?
    /// The status that refused this sale. 2.11.2 ignores this field.
    public var refusedStatus: Int?

    var sale: SaleEvent? { SaleEvent(url: url, body: body) }

    /// A sale that will not leave any more: refused by the server, or an old validation that
    /// stands for none. Kept for the record, out of the 50 that wait.
    var isAside: Bool { refusedStatus != nil || url == OldValidation.path }
}

/// One item that cannot be read must not take the others with it.
private struct ReadableItem: Decodable {
    let item: PendingItem?
    init(from decoder: Decoder) { item = try? PendingItem(from: decoder) }
}

enum Reservation: Equatable {
    case kept(String)
    /// The same event is already on disk, and that copy is the one that leaves.
    case alreadyWaiting
    case notKept
}

private enum PostOutcome {
    case success
    case clientError(Int)
    case retryable
}

/// Minimal, auditable persisted retry for CRITICAL requests only. Replaces the
/// OfflineQueue (incident 03/08/2026: a batch processor re-wrapped the V2 envelope,
/// dropping 100% of `$app_installed`). Every item's `body` is a complete, already-built
/// request — `process()` re-posts it byte-for-byte, and never merges or re-wraps items.
///
/// A sale only leaves when the server accepts it: no limit of attempts or of days, and it is the last
/// to go when the 50 places are taken. Everything else has two re-attempts.
///
/// See `docs/incidents/2026-08-03-critical-event-loss.md` in the React Native SDK.
///
/// Implemented as an `actor`, which serialises access to the stored properties. Note that
/// this is NOT enough on its own: a Swift actor releases its isolation at every `await`, so
/// two `process()` calls interleave across the network hop. `processingLock` below is the
/// explicit guard for that, mirroring the RN implementation.
public actor PendingRetry {
    public static let shared = PendingRetry()

    private var items: [PendingItem] = []
    private var poster: PendingRetryPoster?
    private var debug = false
    private var loaded = false
    /// Whether the disk has what `items` has.
    private var isPersisted = true
    /// Actors are re-entrant: an `await` inside `process()` lets another `process()` in.
    /// There are three independent entry points (the 30s timer, the network-recovery
    /// listener and `initialize()`), so without this flag the same item is POSTed twice in
    /// parallel and BOTH outcomes are applied to it — two retryable results burn
    /// `attempts` 0→1→2 inside one second, collapsing the 1min/5min policy and dropping a
    /// critical event from disk with only a debug-gated log.
    private var processingLock = false
    /// How many times `dispose()` ran: a send that crossed one says nothing about the server.
    private var disposals = 0
    private var timerTask: Task<Void, Never>?
    private var networkUnsubscribe: (() -> Void)?

    private var storage: NativeStorage
    private let storageKey: String

    /// Injectable so tests move the clock instead of waiting real minutes.
    static var nowMs: () -> Double = { Date().timeIntervalSince1970 * 1000 }
    static var processIntervalMs = PaywalloConstants.pendingRetryProcessIntervalMs

    public init(storage: NativeStorage = .shared, storageKey: String = PaywalloConstants.pendingRetryKey) {
        self.storage = storage
        self.storageKey = storageKey
    }

    // MARK: - Lifecycle

    public func initialize(poster: @escaping PendingRetryPoster) async {
        self.poster = poster
        await ensureLoaded()

        if timerTask == nil {
            let intervalNs = UInt64(Self.processIntervalMs) * 1_000_000
            timerTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNs)
                    if Task.isCancelled { return }
                    // In its own task: `dispose()` cancels this one, and the cancellation would
                    // cut the POST in flight and count as a failed attempt.
                    Task { await self?.process() }
                }
            }
        }

        if networkUnsubscribe == nil {
            networkUnsubscribe = NetworkMonitor.shared.addListener { [weak self] online in
                guard online else { return }
                Task { await self?.process() }
            }
        }

        // Fire-and-forget, deliberately: awaiting it would put the sequential network
        // delivery of every recovered item on init's critical path. A device that queued a
        // few criticals while offline would then block `initialize()` for as long as those
        // POSTs take (each bounded only by the 10s HTTP timeout) — no session, no event
        // context, no $app_installed for the current launch. Registering the listener above
        // first also means an offline→online flip during this drain is not missed.
        Task { await self.process() }
    }

    public func setDebug(_ debug: Bool) {
        self.debug = debug
    }

    /// Test seam: installs the poster WITHOUT arming the timer, the network listener or the
    /// initial drain, so a test can drive `process()` deterministically.
    func setPosterForTesting(_ poster: @escaping PendingRetryPoster) {
        self.poster = poster
    }

    /// Test seam: a new launch of the app, with that disk and nothing in memory.
    func relaunchForTesting(storage: NativeStorage) {
        dispose()
        self.storage = storage
        items = []
        loaded = false
        processingLock = false
    }

    /// Stops sending. `items` stays: it equals the disk and knows what is still in flight, while
    /// emptying it made the answer of that send persist an empty list over the waiting purchases.
    public func dispose() {
        timerTask?.cancel()
        timerTask = nil
        networkUnsubscribe?()
        networkUnsubscribe = nil
        poster = nil
        disposals += 1
    }

    // MARK: - Write paths

    /// Persist a request after a failure, for the interval processor to pick up.
    @discardableResult
    public func save(url: String, body: Data, headers: [String: String]) async -> String? {
        await push(url: url, body: body, headers: headers, inFlight: false)
    }

    /// `save()` and `reserve()` of the SDK itself: refused if `deleteUserData()` ran since the request
    /// was asked for. Checked inside the actor, so the `clear()` of a later erase finds the item.
    func save(url: String, body: Data, headers: [String: String], since erasures: Int) async {
        guard !UserDataErasure.stops(url, askedAt: erasures) else { return }
        await save(url: url, body: body, headers: headers)
    }

    func reserve(url: String, body: Data, headers: [String: String], sale: SaleEvent?, since erasures: Int) async -> Reservation {
        guard !UserDataErasure.stops(url, askedAt: erasures) else { return .notKept }
        await ensureLoaded()
        // Without a price the copy on disk will be refused, and it may be the new one that has it.
        if let sale = sale, items.contains(where: { $0.deadLetter != true && $0.sale?.id == sale.id && $0.sale?.hasPrice == true }) {
            log("sale \(sale.transactionId) is already waiting")
            return .alreadyWaiting
        }
        return await reserve(url: url, body: body, headers: headers).map { .kept($0) } ?? .notKept
    }

    /// False as well when the cap took the item out, or the disk refused the last write.
    func isOnDisk(_ id: String) -> Bool {
        isPersisted && items.contains { $0.id == id }
    }

    /// Write-ahead: persist the request BEFORE the network attempt and return the reservation id.
    ///
    /// Why (regression 04/08/2026): write-ahead was introduced to fix a measured ~39% loss of
    /// `$app_installed` — the app being killed during the cold-start network `await` (ATT prompt,
    /// store redirect, impatient user). Removing the journal along with the OfflineQueue moved the
    /// save to AFTER the failure, so a process killed in flight lost the event with no log and no retry.
    ///
    /// Difference from the old design: there, critical NEVER posted directly — delivery was delegated
    /// to the QueueProcessor, which re-wrapped the V2 envelope and dropped 100% of installs on 03/08.
    /// Here delivery remains the direct POST of 2.7.0; only the write was moved earlier. The item is
    /// removed on success.
    ///
    /// Duplicate window: an app killed AFTER the 200 and BEFORE `remove()` re-sends on next boot.
    /// Covered server-side for the two cases that matter — `$app_installed` carries a deterministic
    /// `installEventId`, and a purchase hits the unique `transactions_dedup` index.
    @discardableResult
    public func reserve(url: String, body: Data, headers: [String: String]) async -> String? {
        await push(url: url, body: body, headers: headers, inFlight: true)
    }

    /// Delivery confirmed (or definitive 4xx): the reservation leaves the disk.
    public func remove(_ id: String) async {
        await ensureLoaded()
        let before = items.count
        items.removeAll { $0.id == id }
        guard items.count != before else {
            log("remove() id não encontrado: \(id)")
            return
        }
        await persist()
    }

    /// Retryable failure: releases the reservation for the interval `process()` to take over.
    ///
    /// `nextAt` is recomputed FROM THE FAILURE, not from the reservation. Without this the
    /// write-ahead would silently change the retry policy: a POST that takes 90s to fail would
    /// already be born overdue and retried immediately, instead of the 1min the policy states.
    public func markFailed(_ id: String) async {
        await ensureLoaded()
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].inFlight == true else {
            log("markFailed() id não encontrado ou não está em voo: \(id)")
            return
        }
        items[index].inFlight = false
        items[index].nextAt = Self.nowMs() + Double(PaywalloConstants.pendingRetryDelaysMs[0])
        await persist()
    }

    /// Definitive 4xx. Re-sending cannot change the outcome, but the critical event must not
    /// disappear from disk — that is how the 03/08 incident lost 100% of `$app_installed`.
    /// A refused erase request does leave: kept, it would hold the id of the person who asked.
    public func markDeadLetter(_ id: String, status: Int? = nil) async {
        await ensureLoaded()
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            log("markDeadLetter() id não encontrado: \(id)")
            return
        }
        if items[index].url == UserDataErasure.path {
            items.remove(at: index)
        } else {
            items[index].inFlight = false
            items[index].deadLetter = true
            if let status = status, let sale = items[index].sale {
                items[index].refusedStatus = status
                // Outside the debug guard, as every loss of a sale.
                print("[Paywallo:PendingRetry] VENDA RECUSADA pelo servidor (\(status)), guardada no aparelho: \(sale.transactionId)")
                dropOldestRefused()
            }
        }
        await persist()
    }

    private func dropOldestRefused() {
        let refused = items.filter { $0.refusedStatus != nil }
        guard refused.count > PaywalloConstants.pendingRetryMaxRefusedSales, let oldest = refused.first else { return }
        items.removeAll { $0.id == oldest.id }
        print("[Paywallo:PendingRetry] PERDA: mais de \(PaywalloConstants.pendingRetryMaxRefusedSales) vendas recusadas, descartando a mais antiga: \(oldest.sale?.transactionId ?? "?")")
    }

    private func push(url: String, body: Data, headers: [String: String], inFlight: Bool) async -> String? {
        await ensureLoaded()
        let candidate = PendingItem(
            id: UUID().uuidString,
            url: url,
            body: body,
            headers: headers,
            attempts: 0,
            nextAt: Self.nowMs() + Double(PaywalloConstants.pendingRetryDelaysMs[0]),
            inFlight: inFlight,
            deadLetter: nil
        )

        // Verify encodability BEFORE the item enters the array: one non-encodable item
        // would poison every subsequent persist() of the whole array.
        guard (try? JSONEncoder().encode(candidate)) != nil else {
            log("item não-serializável, descartando sem persistir: \(url)")
            return nil
        }

        if items.filter({ !$0.isAside }).count >= PaywalloConstants.pendingRetryMaxItems, !makeRoom(for: candidate) {
            log("cap MAX_ITEMS atingido só com vendas — \(url) sai sem reserva")
            return nil
        }
        items.append(candidate)
        await persist()
        log("\(inFlight ? "reserved" : "saved") \(url) size: \(items.count)")
        return candidate.id
    }

    /// Takes one item out. Dead letters go first (they will not be retried anyway), then what is idle,
    /// what is in flight, the erase requests and, last, the sales; the oldest of each. False when only
    /// sales are left and the newcomer is not one.
    private func makeRoom(for newcomer: PendingItem) -> Bool {
        func rank(_ item: PendingItem) -> Int {
            if item.sale != nil { return 4 }
            if item.url == UserDataErasure.path { return 3 }
            return item.deadLetter == true ? 0 : item.inFlight == true ? 2 : 1
        }
        let waiting = items.indices.filter { !items[$0].isAside }.map { (index: $0, rank: rank(items[$0])) }
        guard let victim = waiting.min(by: { $0.rank < $1.rank }) else { return true }
        // An erase always gets in: its `clear()` is about to take these sales out.
        if victim.rank == 4, newcomer.sale == nil, newcomer.url != UserDataErasure.path { return false }

        let evicted = items.remove(at: victim.index)
        if victim.rank < 2 {
            log("cap MAX_ITEMS atingido — descartando \(victim.rank == 0 ? "dead-letter" : "ocioso") mais antigo: \(evicted.url)")
        } else {
            // A request that can still fail, with no trace left to retry it. Logged OUTSIDE the debug
            // guard — silent loss is what caused the 03/08 incident.
            print("[Paywallo:PendingRetry] PERDA: fila cheia, descartando \(evicted.sale.map { "a venda \($0.transactionId)" } ?? evicted.url)")
        }
        return true
    }

    // MARK: - Processing

    public func process() async {
        guard poster != nil else { return }
        // Do not burn an attempt while offline: wait for the network to come back (the
        // NetworkMonitor listener fires process() on "online"). Without this gate the 30s
        // interval would spend both attempts in ~6min offline and the critical event would
        // die before the connection returned.
        guard NetworkMonitor.shared.isOnline() else { return }
        // Checked and set with no `await` in between, so this is atomic within the actor.
        guard !processingLock else { return }
        processingLock = true
        defer { processingLock = false }

        await ensureLoaded()
        let now = Self.nowMs()
        // `inFlight` excluded: that reservation's original POST is still in flight in this
        // session. Without the filter, a POST slower than the first retry delay (60s) would be
        // re-sent in parallel by the 30s interval — a duplicate created by the write-ahead itself.
        let due = items.filter { $0.inFlight != true && $0.deadLetter != true && isDue($0, at: now) }
        for item in due {
            // The send before this one took a while: `dispose()` or a network loss ends the pass
            // with the rest on disk, a new `initialize()` changes the poster, and `clear()`
            // leaves nothing to send.
            guard let poster = poster, NetworkMonitor.shared.isOnline() else { return }
            guard items.contains(where: { $0.id == item.id }) else { continue }
            await processItem(item, poster: poster)
        }
    }

    /// No sale waits longer than the last delay: a date further away than that was written before the
    /// clock of the device went back.
    private func isDue(_ item: PendingItem, at now: Double) -> Bool {
        if item.nextAt <= now { return true }
        return item.nextAt > now + Double(PaywalloConstants.pendingRetryDelaysMs.last ?? 0) && item.sale != nil
    }

    private func processItem(_ item: PendingItem, poster: @escaping PendingRetryPoster) async {
        let disposalsBefore = disposals
        let outcome = await attemptPost(item, poster: poster)

        switch outcome {
        case .success:
            items.removeAll { $0.id == item.id }
            await persist()

        case .clientError(let status):
            await markDeadLetter(item.id, status: status)

        case .retryable:
            // Not the server's answer: the SDK stopped or the network went away in mid-send. The
            // attempt is not spent, and the item stays due for the next `initialize()` or "online".
            guard disposals == disposalsBefore, NetworkMonitor.shared.isOnline() else { return }
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index].attempts += 1
            let delays = PaywalloConstants.pendingRetryDelaysMs
            if items[index].attempts >= delays.count, item.sale == nil {
                let url = items[index].url
                items.remove(at: index)
                log("gave up \(url)")
                await persist()
                return
            }
            items[index].nextAt = Self.nowMs() + Double(delays[min(items[index].attempts, delays.count - 1)])
            await persist()
        }
    }

    private func attemptPost(_ item: PendingItem, poster: @escaping PendingRetryPoster) async -> PostOutcome {
        let result = await poster(item.url, item.body, item.headers)
        if result.ok { return .success }
        // A malformed response (no numeric status → 0) is a RETRY, not a drop (fix in 2.7.1).
        if result.status == 429 || result.status >= 500 || result.status == 0 { return .retryable }
        if item.sale != nil, !SaleEvent.refusals.contains(result.status) { return .retryable }
        return .clientError(result.status)
    }

    // MARK: - Persistence

    private func ensureLoaded() async {
        guard !loaded else { return }
        loaded = true
        guard let raw = storage.get(storageKey), let data = raw.data(using: .utf8) else {
            items = []
            return
        }
        guard let parsed = try? JSONDecoder().decode([ReadableItem].self, from: data) else {
            print("[Paywallo:PendingRetry] PERDA: a fila no disco não pôde ser lida")
            items = []
            return
        }
        var readable = parsed.compactMap(\.item)
        if readable.count < parsed.count {
            print("[Paywallo:PendingRetry] PERDA: \(parsed.count - readable.count) item(ns) da fila não puderam ser lidos")
        }
        // An item left on disk as in-flight means the app died mid-delivery. That is precisely
        // the case the write-ahead exists to recover, so it becomes eligible again.
        for index in readable.indices { readable[index].inFlight = false }
        items = Self.migrated(readable)
        if items != readable || readable.count < parsed.count { await persist() }
    }

    /// Puts what an older version left under the rules of this one, in a single write: a validation
    /// becomes the sale it stood for, and a sale given up on with any 4xx is tried again.
    private static func migrated(_ old: [PendingItem]) -> [PendingItem] {
        var waiting = Set(old.compactMap { item -> String? in
            guard !item.isAside, let sale = item.sale, sale.hasPrice else { return nil }
            return sale.transactionId
        })
        return old.compactMap { item in
            var item = item
            if item.url == OldValidation.path {
                let sale = OldValidation.sale(from: item)
                guard let body = sale.body else {
                    print("[Paywallo:PendingRetry] validação antiga sem preço ou de restore(), guardada no aparelho sem virar venda: \(sale.transactionId)")
                    item.deadLetter = true
                    return item
                }
                // The same purchase is already here as a sale, and that one is sent until accepted.
                guard waiting.insert(sale.transactionId).inserted else { return nil }
                return PendingItem(id: item.id, url: EventBatcher.v2BatchEndpoint, body: body, headers: item.headers, attempts: 0, nextAt: 0, inFlight: false)
            }
            if item.deadLetter == true, item.refusedStatus == nil, item.sale != nil {
                item.deadLetter = nil
                item.nextAt = 0
            }
            return item
        }
    }

    private func persist() async {
        guard let data = try? JSONEncoder().encode(items),
              let snapshot = String(data: data, encoding: .utf8)
        else {
            // Defence in depth: push() already rejects non-encodable items, but persist() is
            // best-effort and must never throw to the caller.
            log("persist falhou ao serializar o array — pulando gravação")
            return
        }

        storage.set(storageKey, value: snapshot)
        // UserDefaults never signals a write failure, so verify by read-back. Without this
        // signal, critical items silently fail to persist and vanish on restart (incident 03/08).
        isPersisted = storage.get(storageKey) == snapshot
        if !isPersisted {
            print("[Paywallo:PendingRetry] persist NÃO gravou (storage indisponível) — itens críticos podem se perder no restart")
        }
    }

    // MARK: - Introspection

    public func size() async -> Int {
        await ensureLoaded()
        return items.count
    }

    /// Snapshot of the queue — for tests and diagnostics.
    public func snapshot() async -> [PendingItem] {
        await ensureLoaded()
        return items
    }

    /// Empties the queue, except for the erase requests: without them the server never learns that
    /// a person asked to be forgotten while the device was offline.
    public func clear() async {
        await ensureLoaded()
        let sales = items.filter { $0.sale != nil || $0.url == OldValidation.path }.count
        if sales > 0 { print("[Paywallo:PendingRetry] \(sales) venda(s) por enviar apagada(s) a pedido do app") }
        items.removeAll { $0.url != UserDataErasure.path }
        await persist()
    }

    // MARK: - Helpers

    private func log(_ message: String) {
        guard debug else { return }
        print("[Paywallo:PendingRetry] \(message)")
    }
}
