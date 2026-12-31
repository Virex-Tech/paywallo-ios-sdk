import XCTest
@testable import PaywalloSDK

private final class StubProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    static var requests: [URLRequest] = []

    static func paths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return requests.map { $0.url?.path ?? "" }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()
        let (status, headers, body) = handler?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
private final class FakePresenter: PlacementPresenting {
    var isAvailable = true
    var isPresenting = false
    var isBusy = false
    var presented: [PresentRequest] = []
    var preloaded: [String] = []
    /// What the "user" does with each paywall.
    var act: (PresentRequest, PresentEvents) async -> CloseOutcome = { _, events in
        events.onVisible()
        return .declined
    }
    private var dismissal: CheckedContinuation<CloseOutcome, Never>?

    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome {
        isPresenting = true
        presented.append(request)
        defer { isPresenting = false }
        return await act(request, events)
    }

    func waitForDismiss() async -> CloseOutcome {
        await withCheckedContinuation { dismissal = $0 }
    }

    func preload(_ request: PresentRequest) async { preloaded.append(request.paywallId) }

    var dismissals = 0

    func dismiss() {
        dismissals += 1
        dismissal?.resume(returning: .programmatic)
        dismissal = nil
    }
}

@MainActor
final class PlacementEngineTests: XCTestCase {
    private let version = "11111111-1111-1111-1111-111111111111"
    private var storage: NativeStorage!
    private var directory: URL!
    private var presenter: FakePresenter!
    private var tracked: [(String, [String: AnyCodable])] = []
    private var results: [String] = []

    override func setUp() {
        super.setUp()
        let suite = "placements.\(UUID().uuidString)"
        storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        presenter = FakePresenter()
        tracked = []
        results = []
        StubProtocol.requests = []
        StubProtocol.handler = nil
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func config(
        gating: String = "non_gated",
        variantType: String = "paywall",
        limit: String = "null",
        filter: String = "null",
        placement: String = "onboarding_end"
    ) -> String {
        let variant = variantType == "holdout"
            ? #"{"id":"v1","type":"holdout","percentage":100}"#
            : #"{"id":"v1","type":"paywall","paywallId":"pw1","percentage":100}"#
        return """
        {"schemaVersion":1,"campaigns":[{"id":"c1","placements":["\(placement)"],"audiences":[{
          "id":"a1","epoch":1,"filter":\(filter),"entitlement":{"mode":"unsubscribed"},"limit":\(limit),
          "variants":[\(variant)]}]}],
         "paywalls":{"pw1":{"versionId":"\(version)","settings":{"gating":"\(gating)"},
          "productSlots":[{"slot":"primary","productId":"p1","isDefault":true}]}},
         "products":{"p1":{"name":"Pro","type":"subscription","appleProductId":"pro.month","entitlements":["pro"]}}}
        """
    }

    private func serve(_ config: String?) {
        let version = version
        StubProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/paywall-config") {
                guard let config else { return (500, [:], Data()) }
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"" { return (304, [:], Data()) }
                return (200, ["ETag": "\"e1\""], Data(config.utf8))
            }
            if path.contains("/paywall-content/") {
                return (200, [:], Data(#"{"versionId":"\#(version)","paywallId":"pw1","craftData":"{}"}"#.utf8))
            }
            return (200, [:], Data(#"{"assignments":[]}"#.utf8))
        }
    }

    private func makeEngine(
        newInstall: Bool = false,
        readyTimeoutMs: Int = 2000,
        loadTimeoutMs: Int = 10_000,
        isActive: Bool = true,
        configure: (inout PlacementDependencies) -> Void = { _ in }
    ) -> PlacementEngine {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [StubProtocol.self]
        let http = HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: session)
        )
        var dependencies = PlacementDependencies(
            api: ApiClient(httpClient: http, appKey: "pk_test"),
            distinctId: { "user-1" },
            track: { [weak self] name, properties, _ in
                MainActor.assertOnMain { self?.tracked.append((name, properties)) }
            }
        )
        dependencies.storage = storage
        dependencies.contentDirectory = directory
        dependencies.isNewInstall = { newInstall }
        configure(&dependencies)
        let engine = PlacementEngine(readyTimeoutMs: readyTimeoutMs, loadTimeoutMs: loadTimeoutMs)
        engine.start(dependencies, presenter: presenter, isActive: isActive)
        return engine
    }

    // MARK: - Network never holds the screen

    /// Two campaigns: the placement and the `paywall_decline` exit offer (`pw2`).
    private func exitOfferConfig() -> String {
        let second = "22222222-2222-2222-2222-222222222222"
        return """
        {"schemaVersion":1,"campaigns":[
          {"id":"c1","placements":["onboarding_end"],"audiences":[{"id":"a1","epoch":1,"filter":null,
           "entitlement":{"mode":"unsubscribed"},"limit":null,
           "variants":[{"id":"v1","type":"paywall","paywallId":"pw1","percentage":100}]}]},
          {"id":"c2","placements":["paywall_decline","offer"],"audiences":[{"id":"a2","epoch":1,"filter":null,
           "entitlement":{"mode":"unsubscribed"},"limit":null,
           "variants":[{"id":"v2","type":"paywall","paywallId":"pw2","percentage":100}]}]}],
         "paywalls":{"pw1":{"versionId":"\(version)","settings":{"gating":"non_gated"},"productSlots":[]},
                     "pw2":{"versionId":"\(second)","settings":{"gating":"non_gated"},"productSlots":[]}},
         "products":{}}
        """
    }

    /// Serves `exitOfferConfig` with the content of the offer broken.
    private func serveBrokenOffer() {
        serve(exitOfferConfig())
        let healthy = StubProtocol.handler
        StubProtocol.handler = { request in
            if request.url?.path.contains("22222222") == true { return (500, [:], Data()) }
            return healthy?(request) ?? (500, [:], Data())
        }
    }

    private func slow(_ fragment: String, seconds: Double) {
        let healthy = StubProtocol.handler
        StubProtocol.handler = { request in
            if request.url?.path.contains(fragment) == true { Thread.sleep(forTimeInterval: seconds) }
            return healthy?(request) ?? (500, [:], Data())
        }
    }

    private func elapsed(_ work: () async -> Void) async -> Double {
        let start = Date()
        await work()
        return Date().timeIntervalSince(start)
    }

    func testFailedExitOfferKeepsTheResultOfTheLastPaywallSeen() async {
        serveBrokenOffer()
        await register(makeEngine())

        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
    }

    func testExitOfferKnowsWhichPaywallWasClosed() async {
        serve(exitOfferConfig())
        await register(makeEngine())

        XCTAssertEqual(presenter.presented.map(\.paywallId), ["pw1", "pw2"])
        guard case .object(let context)? = presenter.presented.last?.context else { return XCTFail("no context") }
        XCTAssertEqual(context["params"], .object([
            "paywall_id": .string("pw1"), "presented_by_event_name": .string("onboarding_end"),
        ]))
    }

    func testFailedReplacementDoesNotCloseTheOpenPaywall() async {
        serveBrokenOffer()
        var dismissedByOffer = false
        presenter.act = { [presenter] _, events in
            events.onVisible()
            events.onCustomPlacement("offer", [:])
            try? await Task.sleep(nanoseconds: 300_000_000)
            dismissedByOffer = presenter?.dismissals ?? 0 > 0
            return .purchased
        }
        await register(makeEngine())

        XCTAssertFalse(dismissedByOffer)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testTheOfferOfAnAbandonKnowsWhichPurchaseMayStillBeCharged() async {
        serve(exitOfferConfig())
        presenter.act = { [presenter] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            events.onPurchaseProblem("offer", "pro.month")
            return await presenter!.waitForDismiss()
        }

        await register(makeEngine())

        XCTAssertEqual(presenter.presented.map(\.awaitedProductId), [nil, "pro.month"])
    }

    func testAbandonOfferDoesNotCoverANewPurchase() async {
        serve(exitOfferConfig())
        presenter.act = { [presenter] _, events in
            events.onVisible()
            presenter?.isBusy = true
            events.onPurchaseProblem("offer", "pro.month")
            try? await Task.sleep(nanoseconds: 300_000_000)
            return .purchased
        }
        await register(makeEngine())

        XCTAssertEqual(presenter.dismissals, 0)
        XCTAssertEqual(presenter.presented.count, 1)
    }

    func testCachedConfigDoesNotWaitForTheNetworkBehindTheAutomatics() async {
        serve(config())
        await register(makeEngine())
        slow("/paywall-config", seconds: 3)
        results = []
        let engine = makeEngine()
        // The config request in flight means the automatics are already queued ahead.
        await waitForRequests("/paywall-config", 2)

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 1.5)
        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
    }

    private func waitForRequests(_ fragment: String, _ count: Int = 1) async {
        for _ in 0..<400 where StubProtocol.paths().filter({ $0.contains(fragment) }).count < count {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func pause(_ milliseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    /// `exitOfferConfig` with the content of the offer taking `seconds`.
    private func serveSlowOffer(seconds: Double) {
        serve(exitOfferConfig())
        slow("22222222", seconds: seconds)
    }

    // MARK: - Exit offers

    func testNoExitOfferAfterAPaywallThatNeverAppeared() async {
        serve(exitOfferConfig())
        presenter.act = { _, _ in .declined }

        await register(makeEngine())

        XCTAssertEqual(presenter.presented.count, 1)
    }

    func testAPaywallAlreadyPaidReceivesNoOffer() async {
        serveSlowOffer(seconds: 0.2)
        presenter.act = { [weak self] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            events.onCustomPlacement("offer", [:])
            // Paid, but still leaving the screen while the offer finishes loading.
            events.onFinish(false)
            await self?.pause(800)
            return .purchased
        }

        await register(makeEngine())

        XCTAssertEqual(presenter.dismissals, 0)
        XCTAssertEqual(presenter.presented.count, 1)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testClosingDoesNotWaitForAnOfferStillLoading() async {
        serveSlowOffer(seconds: 3)
        presenter.act = { [weak self] _, events in
            events.onVisible()
            events.onCustomPlacement("offer", [:])
            await self?.pause(100)
            return .purchased
        }
        let engine = makeEngine()

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 1.5)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testGoingBackToBuyingDropsTheOfferStillLoading() async {
        serveSlowOffer(seconds: 0.2)
        var dismissalsWhileBuying = -1
        presenter.act = { [weak self, presenter] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            events.onPurchaseProblem("offer", "pro.month")
            await self?.pause(50)
            events.onStoreStart()
            await self?.pause(800)
            dismissalsWhileBuying = presenter?.dismissals ?? -1
            return .purchased
        }

        await register(makeEngine())

        XCTAssertEqual(dismissalsWhileBuying, 0)
        XCTAssertEqual(presenter.presented.count, 1)
    }

    func testNoExitOfferWhenThePaywallGaveUpOnAPurchase() async {
        serve(exitOfferConfig())
        presenter.act = { _, events in
            events.onVisible()
            events.onFinish(true)
            return .declined
        }

        await register(makeEngine())

        XCTAssertEqual(presenter.presented.count, 1)
        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
    }

    func testAnOfferThatNeverAppearedDoesNotDecideTheResult() async {
        serve(exitOfferConfig())
        presenter.act = { request, events in
            guard request.paywallId == "pw1" else { return .loadFailed }
            events.onVisible()
            return .declined
        }

        await register(makeEngine())

        XCTAssertEqual(presenter.presented.count, 2)
        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
    }

    func testNoExitOfferNorWriteAfterAReset() async {
        serve(exitOfferConfig())
        var engine: PlacementEngine!
        var updated = 0
        engine = makeEngine(configure: { $0.updateProperties = { _ in updated += 1 } })
        presenter.act = { request, events in
            events.onVisible()
            await engine.clear()
            events.onUserAttributes(["plan": .string("x")])
            return .declined
        }

        await register(engine)
        await pause(100)

        XCTAssertEqual(presenter.presented.map(\.paywallId), ["pw1"])
        XCTAssertNil(engine.runtime?.store.state.occurrences["paywall_decline"])
        XCTAssertTrue(engine.runtime?.store.state.assignments.isEmpty ?? false)
        XCTAssertTrue(engine.runtime?.store.state.hits.isEmpty ?? false)
        XCTAssertEqual(updated, 0)
    }

    /// `exitOfferConfig` with the offer on the automatic placement of a cancelled purchase.
    private func serveAbandonOffer(delay: Double = 0) {
        serve(exitOfferConfig().replacingOccurrences(of: #""offer""#, with: #""transaction_abandon""#))
        if delay > 0 { slow("22222222", seconds: delay) }
    }

    func testNoAbandonOfferWhenTheUserChangesWhileItLoads() async {
        serveAbandonOffer(delay: 0.2)
        var user = "user-1"
        presenter.act = { [weak self] _, events in
            events.onVisible()
            events.onPurchaseProblem("transaction_abandon", "pro.month")
            await self?.pause(50)
            user = "user-2"
            await self?.pause(500)
            return .purchased
        }

        await register(makeEngine(configure: { $0.distinctId = { user } }))

        XCTAssertEqual(presenter.dismissals, 0)
        XCTAssertEqual(presenter.presented.count, 1)
    }

    func testThePageKnowsWhetherTheAbandonOfferTookOver() async {
        serveAbandonOffer()
        var swap: Task<Bool, Never>?
        presenter.act = { [presenter] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            XCTAssertNil(events.pendingSwap())
            events.onPurchaseProblem("transaction_abandon", "pro.month")
            swap = events.pendingSwap()
            return await presenter!.waitForDismiss()
        }

        await register(makeEngine())

        let swapped = await swap?.value
        XCTAssertEqual(swapped, true)
        XCTAssertEqual(presenter.presented.count, 2)
    }

    func testAPurchaseThatStaysOpenDecidesTheResultAndDropsTheAbandonOffer() async {
        serveAbandonOffer(delay: 0.2)
        let completed = DeadlineBox<Int>()
        presenter.act = { [weak self] _, events in
            events.onVisible()
            events.onPurchaseProblem("transaction_abandon", "pro.month")
            events.onPurchased()
            await self?.pause(500)
            return .programmatic
        }
        let engine = makeEngine(configure: { dependencies in
            dependencies.purchaseCompleted = { completed.value = (completed.value ?? 0) + 1 }
        })

        await register(engine)
        await pause(50)

        XCTAssertEqual(presenter.dismissals, 0)
        XCTAssertEqual(presenter.presented.count, 1)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
        XCTAssertEqual(completed.value, 2, "at the purchase and at the close")
    }

    func testAPlacementOfTheAppStillOpensOverAPaidPaywall() async {
        serve(exitOfferConfig())
        presenter.act = { [presenter] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            events.onPurchased()
            events.onCustomPlacement("offer", [:])
            return await presenter!.waitForDismiss()
        }

        await register(makeEngine())

        XCTAssertEqual(presenter.presented.count, 2)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testASurveyIsShownOncePerUserAndPaywall() async throws {
        let surveys = #""surveys":[{"id":"s","showOn":"close","title":"t","options":[{"id":"o","title":"o"}],"percentage":100}],"#
        serve(config().replacingOccurrences(of: #""productSlots""#, with: surveys + #""productSlots""#))
        var claims: [Bool] = []
        var user = "user-1"
        presenter.act = { request, events in
            events.onVisible()
            claims.append(request.surveys.first.map { events.claimSurvey($0) } ?? false)
            return .programmatic
        }
        let engine = makeEngine(configure: { $0.distinctId = { user } })
        await register(engine)
        await register(engine)
        user = "user-2"
        await register(engine)
        XCTAssertEqual(claims, [true, false, true])

        // The state saved before surveys existed still loads.
        let old = #"{"installedAt":5,"views":2,"occurrences":{},"hits":{},"assignments":{}}"#
        XCTAssertEqual(try JSONDecoder().decode(PlacementState.self, from: Data(old.utf8)).views, 2)
    }

    // MARK: - dismissPaywall()

    func testDismissDuringTheDecisionCancelsTheOpening() async {
        serve(config())
        var engine: PlacementEngine!
        var armed = false
        engine = makeEngine(configure: { dependencies in
            dependencies.remoteSubscription = {
                await MainActor.run { if armed { engine.dismiss() } }
                return nil
            }
        })
        await engine.preload([])
        armed = true

        await register(engine)

        XCTAssertTrue(presenter.presented.isEmpty)
    }

    func testDismissDoesNotWaitForTheContent() async {
        serve(config())
        slow("/paywall-content/", seconds: 3)
        let engine = makeEngine()
        let running = Task { await register(engine) }
        // Decided, so the session that waits for the content exists.
        // A thread still asleep from an earlier test may delay the config.
        for _ in 0..<2000 where triggers().isEmpty { await pause(5) }
        await pause(50)

        let seconds = await elapsed {
            engine.dismiss()
            await running.value
        }

        XCTAssertLessThan(seconds, 1.5)
    }

    func testDismissWhileTheOfferReplacesThePaywallCancelsIt() async {
        serve(exitOfferConfig())
        var engine: PlacementEngine!
        engine = makeEngine()
        presenter.act = { [weak self, presenter] request, events in
            events.onVisible()
            guard request.paywallId == "pw1" else { return .declined }
            events.onCustomPlacement("offer", [:])
            let outcome = await presenter!.waitForDismiss()
            engine.dismiss()
            await self?.pause(100)
            return outcome
        }

        await register(engine)

        XCTAssertEqual(presenter.presented.count, 1)
    }

    // MARK: - Opened in the background

    func testOpeningPlacementsWaitForTheFirstScreen() async {
        serve(config(placement: "app_launch"))
        let engine = makeEngine(newInstall: true, isActive: false)
        engine.fire("session_start")
        engine.fire("session_start")
        await engine.preload(nil)
        // What the app itself asks for does not wait.
        await register(engine, "other")
        XCTAssertEqual(results, ["skip:placement_not_found", "feature"])
        await pause(50)
        XCTAssertTrue(presenter.presented.isEmpty)
        let opening = ["app_install", "app_launch", "session_start"]
        func totals() -> [Int?] { opening.map { engine.runtime?.store.state.occurrences[$0]?.total } }
        XCTAssertEqual(totals(), [nil, nil, nil])

        engine.becameActive()
        engine.becameActive()
        // The session announces the same opening a moment later.
        engine.fire("session_start")
        for _ in 0..<400 where presenter.presented.isEmpty || totals().contains(nil) { await pause(5) }
        await pause(50)

        XCTAssertEqual(presenter.presented.map(\.tracking.placement), ["app_launch"])
        XCTAssertEqual(totals(), [1, 1, 1])
    }

    /// The process may die in the background, before anyone sees the app.
    func testAnInstallNeverSeenGoesOutOnTheNextLaunchOnce() async {
        serve(config(placement: "app_install"))
        let background = makeEngine(newInstall: true, isActive: false)
        await background.preload(nil)
        XCTAssertTrue(presenter.presented.isEmpty)

        // By now the SDK left its marks: not a new install anymore.
        let second = makeEngine()
        for _ in 0..<400 where presenter.presented.isEmpty { await pause(5) }
        await pause(50)
        XCTAssertEqual(presenter.presented.map { $0.tracking.placement }, ["app_install"])
        XCTAssertNil(second.runtime?.store.state.installPending)

        let third = makeEngine()
        await third.preload(nil)
        await register(third, "other")
        await pause(50)
        XCTAssertEqual(presenter.presented.count, 1)
        XCTAssertEqual(third.runtime?.store.state.occurrences["app_install"]?.total, 1)
    }

    func testAnUpdateFromAVersionWithoutThePendingMarkIsNotAnInstall() {
        storage.set(
            PlacementStore.storageKey,
            value: #"{"installedAt":5,"views":2,"occurrences":{},"hits":{},"assignments":{}}"#
        )
        let store = PlacementStore(storage: storage)

        store.load(firstSeen: nil, isNewInstall: true)

        XCTAssertFalse(store.isFirstLaunch)
        XCTAssertEqual(store.state.installedAt, 5)
    }

    // MARK: - The store does not answer

    func testAStoreThatDoesNotAnswerDoesNotHoldTheDecision() async {
        serve(config())
        let engine = makeEngine(configure: { dependencies in
            dependencies.localProductIds = {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                return []
            }
        })

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 8)
        XCTAssertEqual(presenter.presented.count, 1)
    }

    // MARK: - Device attributes read in the background

    private func device(_ engine: PlacementEngine) async -> [String: JSONValue] {
        let empty = PlacementConfigDocument(schemaVersion: 1, campaigns: [], paywalls: nil, products: nil)
        let snapshot = await engine.takeSnapshot(empty, placement: "p", params: [:], needsSubscription: true)
        return snapshot.context.device
    }

    private func serve(adding extra: [String: String]) {
        serve(config())
        let healthy = StubProtocol.handler
        StubProtocol.handler = { request in
            let (status, headers, body) = healthy?(request) ?? (500, [:], Data())
            return (status, headers.merging(extra) { _, new in new }, body)
        }
    }

    func testTheCountryOfTheIpComesInThe200AndInThe304() async {
        serve(adding: ["X-Paywallo-Country": "BR"])
        let engine = makeEngine()
        await engine.preload([])
        let first = await device(engine)["ipCountry"]
        XCTAssertEqual(first, .string("BR"))

        // From here on the etag matches: every answer is a 304.
        let answers: [(headers: [String: String], expected: String)] = [
            (["x-paywallo-country": "us"], "US"), ([:], "US"), (["X-Paywallo-Country": "?"], "US"),
        ]
        for answer in answers {
            serve(adding: answer.headers)
            let updated = await engine.runtime?.config.refresh()
            XCTAssertEqual(updated, false)
            let country = await device(engine)["ipCountry"]
            XCTAssertEqual(country, .string(answer.expected), "\(answer.headers)")
        }

        let nextLaunch = await device(makeEngine())["ipCountry"]
        XCTAssertEqual(nextLaunch, .string("US"))
    }

    func testTheDecisionDoesNotWaitForTheStorefront() async {
        serve(config())
        let gate = DeadlineGate()
        let engine = makeEngine(configure: { dependencies in
            dependencies.storefrontCountry = {
                await gate.wait()
                return "BR"
            }
        })
        await register(engine)
        XCTAssertEqual(presenter.presented.count, 1)
        let before = await device(engine)["storefrontCountry"]
        XCTAssertNil(before)

        await gate.fire()
        for _ in 0..<400 where storage.get(PaywalloConstants.storefrontCountryKey) == nil { await pause(5) }
        let after = await device(engine)["storefrontCountry"]
        XCTAssertEqual(after, .string("BR"))

        let nextLaunch = await device(makeEngine())["storefrontCountry"]
        XCTAssertEqual(nextLaunch, .string("BR"), "a store that does not say keeps the last answer")
    }

    func testTheSubscriptionStateIsTheServersOrTheLastOneSaved() async {
        serve(config())
        func answer(_ state: String) -> ConfirmedSubscription {
            ConfirmedSubscription(
                status: SubscriptionStatusResponse(
                    hasActiveSubscription: false, subscription: nil, subscriptionState: state
                ),
                confirmedAt: Date()
            )
        }
        let billing = answer("billing_issue")
        let expired = answer("expired")
        let answered = await device(makeEngine(configure: { dependencies in
            dependencies.remoteSubscription = { billing }
            dependencies.savedSubscription = { expired }
        }))
        XCTAssertEqual(answered["subscriptionState"], .string("billing_issue"))

        let mute = await device(makeEngine(configure: { dependencies in
            dependencies.savedSubscription = { expired }
        }))
        XCTAssertEqual(mute["subscriptionState"], .string("expired"))
        XCTAssertEqual(mute["subscriptionStatus"], .string("unknown"), "the saved state does not decide access")

        let never = await device(makeEngine())
        XCTAssertNil(never["subscriptionState"])

        for unaware in [answer("none"), expired] {
            let subscriber = await device(makeEngine(configure: { dependencies in
                dependencies.localProductIds = { ["pro.month"] }
                dependencies.remoteSubscription = { unaware }
            }))
            XCTAssertNil(subscriber["subscriptionState"], "the device has access, the server does not know it")
            XCTAssertEqual(subscriber["subscriptionStatus"], .string("active"))
        }
    }

    // MARK: - Without a cached config

    func testAutomaticWaitsForTheFirstConfig() async {
        serve(config(placement: "app_launch"))
        slow("/paywall-config", seconds: 0.3)

        _ = makeEngine()
        for _ in 0..<400 where presenter.presented.isEmpty { await pause(5) }

        XCTAssertEqual(presenter.presented.first?.tracking.placement, "app_launch")
    }

    func testAutomaticWaitingForTheConfigDoesNotHoldTheApp() async {
        serve(config())
        slow("/paywall-config", seconds: 2)
        presenter.isAvailable = false
        let engine = makeEngine()
        await waitForRequests("/paywall-config")

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 1)
        XCTAssertEqual(results, ["error:no_presenter"])
    }

    func testThePresenterGetsTheDeadlineOfTheDownload() async {
        serve(config())

        await register(makeEngine())

        XCTAssertNotNil(presenter.presented.first?.deadline)
    }

    func testSlowContentIsLoadFailedAtTheSingleDeadline() async {
        serve(config())
        slow("/paywall-content/", seconds: 2)
        let engine = makeEngine(loadTimeoutMs: 300)

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 1.5)
        XCTAssertEqual(results, ["error:load_failed", "feature"])
    }

    func testDismissWhileLoadingCancelsTheOpening() async {
        serve(config())
        slow("/paywall-content/", seconds: 1)
        let engine = makeEngine()
        let running = Task { await register(engine) }
        for _ in 0..<200 where !StubProtocol.paths().contains(where: { $0.contains("/paywall-content/") }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        engine.dismiss()
        await running.value

        XCTAssertTrue(presenter.presented.isEmpty)
        XCTAssertEqual(results, ["dismiss:declined", "feature"])
    }

    func testResetDuringARegisterWritesNothingToTheNewState() async {
        serve(config())
        var engine: PlacementEngine!
        var armed = false
        engine = makeEngine(configure: { dependencies in
            dependencies.remoteSubscription = {
                if await MainActor.run(body: { armed }) { await engine.clear() }
                return nil
            }
        })
        await engine.preload([])
        armed = true

        await register(engine)

        XCTAssertNil(engine.runtime?.store.state.occurrences["onboarding_end"])
        XCTAssertTrue(engine.runtime?.store.state.assignments.isEmpty ?? false)
        XCTAssertTrue(engine.runtime?.store.state.hits.isEmpty ?? false)
    }

    func testPaidFeatureDoesNotWaitForTheSubscriptionRefresh() async {
        serve(config(gating: "gated"))
        presenter.act = { _, events in
            events.onVisible()
            return .purchased
        }
        let engine = makeEngine(configure: { dependencies in
            dependencies.purchaseCompleted = { try? await Task.sleep(nanoseconds: 3_000_000_000) }
        })

        let seconds = await elapsed { await register(engine) }

        XCTAssertLessThan(seconds, 1.5)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testTheInitWaitIsCountedOnceNotPerQueuedRegister() async {
        serve(config())
        let engine = makeEngine(readyTimeoutMs: 600, configure: { dependencies in
            dependencies.firstSeen = {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
        })

        let seconds = await elapsed {
            let calls = (0..<3).map { _ in Task { await register(engine) } }
            for call in calls { await call.value }
        }

        XCTAssertLessThan(seconds, 1.2)
        XCTAssertEqual(results, ["error:not_ready", "error:not_ready", "error:not_ready"])
    }

    private func handler() -> PlacementHandler {
        PlacementHandler(
            onPresent: { [weak self] in self?.results.append("present") },
            onDismiss: { [weak self] in self?.results.append("dismiss:\($0.rawValue)") },
            onSkip: { [weak self] in self?.results.append("skip:\($0.rawValue)") },
            onError: { [weak self] in self?.results.append("error:\($0.code)") }
        )
    }

    private func register(_ engine: PlacementEngine, _ placement: String = "onboarding_end") async {
        let call = PlacementCall(placement: placement, handler: handler(), feature: { [weak self] in
            self?.results.append("feature")
        })
        await engine.register(call).value
    }

    private func triggers() -> [String] {
        tracked.filter { $0.0 == "$paywall_trigger" }.compactMap { $0.1["result"]?.value as? String }
    }

    func testInvalidAndAutomaticNamesAreRefused() async {
        serve(config())
        let engine = makeEngine()
        for name in ["1bad", "app_launch", "paywall", String(repeating: "a", count: 65)] {
            await register(engine, name)
        }
        XCTAssertEqual(results, Array(repeating: "error:invalid_placement", count: 4))
    }

    func testUnknownPlacementSkipsAndRunsFeatureWithoutTrigger() async {
        serve(config())
        await register(makeEngine(), "other")
        XCTAssertEqual(results, ["skip:placement_not_found", "feature"])
        XCTAssertEqual(triggers(), [])
    }

    func testNonGatedCloseRunsFeature() async {
        serve(config())
        await register(makeEngine())
        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
        XCTAssertEqual(triggers(), ["paywall"])
        XCTAssertEqual(presenter.presented.first?.craftData, "{}")
    }

    func testGatedCloseDoesNotRunFeatureButPurchaseDoes() async {
        serve(config(gating: "gated"))
        let engine = makeEngine()
        await register(engine)
        XCTAssertEqual(results, ["present", "dismiss:declined"])

        results = []
        presenter.act = { _, events in
            events.onVisible()
            return .purchased
        }
        await register(engine)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
    }

    func testLoadFailedOfANonGatedPaywallRunsFeatureAndDoesNotCountTheLimit() async {
        serve(config(limit: #"{"count":1,"unit":"ever"}"#))
        let engine = makeEngine()
        presenter.act = { _, _ in .loadFailed }
        await register(engine)
        await register(engine)
        XCTAssertEqual(results, ["error:load_failed", "feature", "error:load_failed", "feature"])
    }

    func testLoadFailedOfAGatedPaywallNeverRunsFeature() async {
        serve(config(gating: "gated", limit: #"{"count":1,"unit":"ever"}"#))
        let engine = makeEngine()
        presenter.act = { _, _ in .loadFailed }
        await register(engine)
        await register(engine)
        XCTAssertEqual(results, ["error:load_failed", "error:load_failed"])
    }

    func testLimitCountsWhenVisible() async {
        serve(config(limit: #"{"count":1,"unit":"ever"}"#))
        let engine = makeEngine()
        await register(engine)
        results = []
        await register(engine)
        XCTAssertEqual(results, ["skip:no_audience_match", "feature"])
        XCTAssertEqual(triggers(), ["paywall", "skipped"])
    }

    // MARK: - Test mode

    private func tester() -> TestMode {
        let mode = TestMode(storage: MemoryStorage.make())
        mode.setUser("user-1")
        mode.answer(until: Date().addingTimeInterval(3600), userId: "user-1")
        return mode
    }

    func testATesterSeesThePaywallAgainDespiteTheLimit() async {
        serve(config(limit: #"{"count":1,"unit":"ever"}"#))
        let mode = tester()
        let engine = makeEngine { $0.testMode = mode }
        await register(engine)
        await register(engine)
        XCTAssertEqual(triggers(), ["paywall", "paywall"])
        XCTAssertEqual(presenter.presented.map(\.isTest), [true, true])
        XCTAssertTrue(tracked.allSatisfy { $0.1["testMode"]?.value as? Bool == true })
        // The server keeps testers out and answers no assignment: the local decision stands.
        XCTAssertEqual(engine.runtime?.store.state.assignments["a1"]?.variantId, "v1")
    }

    func testASimulatedPurchaseGivesAccessWithoutTellingTheServer() async {
        serve(config(gating: "gated"))
        let mode = tester()
        var refreshes = 0
        let engine = makeEngine {
            $0.testMode = mode
            $0.purchaseCompleted = { refreshes += 1 }
        }
        presenter.act = { _, events in
            events.onVisible()
            events.onPurchased()
            _ = mode.record("pro.month", isTrial: true, buyer: "user-1")
            return .purchased
        }
        await register(engine)
        XCTAssertEqual(results, ["present", "dismiss:purchased", "feature"])
        await pause(50)
        XCTAssertEqual(refreshes, 0)

        let bought = await device(engine)
        XCTAssertEqual(bought["subscriptionStatus"], .string("active"))
        XCTAssertEqual(bought["subscriptionState"], .string("trial"))
        await register(engine)
        XCTAssertEqual(presenter.presented.count, 1, "a subscriber is out of the audience")

        mode.setUser("other")
        let after = await device(engine)
        XCTAssertNotEqual(after["subscriptionStatus"], .string("active"))
        XCTAssertNil(after["subscriptionState"])
    }

    func testTheSubscriptionStateOfTheServerComesBeforeTheSimulatedOne() async {
        serve(config())
        let mode = tester()
        mode.record("pro.month", isTrial: false, buyer: "user-1")
        for (state, expected) in [("trial", "trial"), ("expired", "active")] {
            let answer = ConfirmedSubscription(
                status: SubscriptionStatusResponse(
                    hasActiveSubscription: state == "trial", subscription: nil, subscriptionState: state
                ),
                confirmedAt: Date()
            )
            let got = await device(makeEngine(configure: { dependencies in
                dependencies.testMode = mode
                dependencies.remoteSubscription = { answer }
            }))
            XCTAssertEqual(got["subscriptionState"], .string(expected), state)
        }
    }

    func testTheStatusIsConfirmedOnLaunchWithoutHoldingTheDecision() async {
        serve(config())
        let gate = DeadlineGate()
        var asked = 0
        let engine = makeEngine(configure: { dependencies in
            dependencies.confirmSubscription = {
                asked += 1
                await gate.wait()
            }
        })
        await register(engine)
        XCTAssertEqual(presenter.presented.count, 1)
        for _ in 0..<400 where asked == 0 { await pause(5) }
        XCTAssertEqual(asked, 1)
        await gate.fire()
    }

    func testWhoHasNoCampaignDoesNotConfirmTheStatus() async {
        serve(#"{"schemaVersion":1,"campaigns":[]}"#)
        var asked = 0
        let engine = makeEngine(configure: { $0.confirmSubscription = { asked += 1 } })
        await register(engine)
        await pause(100)
        XCTAssertEqual(asked, 0)
    }

    func testHoldoutCountsAndSkips() async {
        serve(config(variantType: "holdout", limit: #"{"count":1,"unit":"ever"}"#))
        let engine = makeEngine()
        await register(engine)
        await register(engine)
        XCTAssertEqual(results, ["skip:holdout", "feature", "skip:no_audience_match", "feature"])
        XCTAssertEqual(triggers(), ["holdout", "skipped"])
    }

    func testSecondRegisterWhilePaywallOpenIsAlreadyPresented() async {
        serve(config())
        let engine = makeEngine()
        let presenter = presenter!
        presenter.act = { _, events in
            events.onVisible()
            return await presenter.waitForDismiss()
        }
        let first = engine.register(PlacementCall(placement: "onboarding_end", handler: handler()))
        while presenter.presented.isEmpty { await Task.yield() }
        await register(engine)
        XCTAssertEqual(results.last, "error:already_presented")
        engine.dismiss()
        await first.value
        XCTAssertEqual(triggers(), ["paywall", "error"])
    }

    func testDismissPaywallFollowsTheClosingRule() async {
        serve(config(gating: "gated"))
        let engine = makeEngine()
        let presenter = presenter!
        presenter.act = { _, events in
            events.onVisible()
            return await presenter.waitForDismiss()
        }
        let call = PlacementCall(placement: "onboarding_end", handler: handler(), feature: { [weak self] in
            self?.results.append("feature")
        })
        let task = engine.register(call)
        while presenter.presented.isEmpty { await Task.yield() }
        engine.dismiss()
        await task.value
        XCTAssertEqual(results, ["present", "dismiss:declined"])
    }

    func testCachedConfigWorksOfflineAndSendsEtag() async {
        serve(config())
        await register(makeEngine())
        serve(nil)
        results = []
        await register(makeEngine())
        XCTAssertEqual(results, ["present", "dismiss:declined", "feature"])
        let etags = StubProtocol.requests.compactMap { $0.value(forHTTPHeaderField: "If-None-Match") }
        XCTAssertTrue(etags.contains("\"e1\""))
    }

    func testNoConfigIsConfigUnavailable() async {
        serve(nil)
        await register(makeEngine())
        XCTAssertEqual(results, ["error:config_unavailable"])
    }

    func testPreloadFetchesNothingWhenNothingIsReachable() async {
        serve(config(filter: #"{"field":"device.platform","operator":"is","value":"android"}"#))
        let engine = makeEngine()
        await engine.preload(nil)
        XCTAssertEqual(StubProtocol.paths().filter { $0.hasSuffix("/paywall-config") }.count, 1)
        XCTAssertEqual(StubProtocol.paths().filter { $0.contains("paywall-content") }, [])
        XCTAssertEqual(presenter.preloaded, [])
    }

    func testPreloadTreatsParamsAsMaybe() async {
        serve(config(filter: #"{"field":"params.x","operator":"is","value":"1"}"#))
        await makeEngine().preload(["onboarding_end"])
        XCTAssertTrue(presenter.preloaded.contains("pw1"))
    }

    func testAppInstallOnlyOnANewInstall() async {
        serve(config(placement: "app_install"))
        let old = makeEngine(newInstall: false)
        await old.preload(nil)
        await register(old, "other")
        XCTAssertEqual(presenter.presented.count, 0)

        storage.remove(PlacementStore.storageKey)
        let fresh = makeEngine(newInstall: true)
        await fresh.preload(nil)
        while presenter.presented.isEmpty { await Task.yield() }
        XCTAssertEqual(presenter.presented.first?.tracking.placement, "app_install")
    }

    func testAssignmentIsSyncedOnce() async {
        serve(config())
        let engine = makeEngine()
        await register(engine)
        await register(engine)
        for _ in 0..<200 where engine.runtime?.store.state.assignments["a1"]?.synced != true {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(engine.runtime?.store.state.assignments["a1"]?.synced, true)
        XCTAssertEqual(StubProtocol.paths().filter { $0.hasSuffix("paywall-assignments") }.count, 1)
        await engine.clear()
        XCTAssertEqual(engine.runtime?.store.state.assignments.count, 0)
    }

    func testPresentationResultDoesNotRecord() async {
        serve(config())
        let engine = makeEngine()
        let result = await engine.presentationResult("onboarding_end", params: [:])
        guard case .paywall(let paywallId, _, _, _) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(paywallId, "pw1")
        XCTAssertEqual(engine.runtime?.store.state.occurrences["onboarding_end"], nil)
        XCTAssertEqual(tracked.count, 0)
    }

    func testEntitlementsComeFromLocalAndServer() {
        let products = [
            "p1": ConfigProduct(name: "Pro", type: "subscription", appleProductId: "a", googleProductId: nil, entitlements: ["pro"]),
            "p2": ConfigProduct(name: "Coins", type: "consumable", appleProductId: "c", googleProductId: nil, entitlements: []),
        ]
        let local = SubscriptionSnapshot.resolve(localProductIds: ["a"], remote: nil, products: products)
        XCTAssertEqual(local, SubscriptionSnapshot(status: .active, entitlements: ["pro"]))
        XCTAssertEqual(SubscriptionSnapshot.resolve(localProductIds: ["c"], remote: nil, products: products).status, .unknown)
        XCTAssertEqual(SubscriptionSnapshot.resolve(localProductIds: ["?"], remote: nil, products: products).status, .active)
        let none = SubscriptionStatusResponse(hasActiveSubscription: false, subscription: nil)
        XCTAssertEqual(SubscriptionSnapshot.resolve(localProductIds: [], remote: none, products: products).status, .inactive)
        XCTAssertEqual(
            SubscriptionSnapshot.resolve(localProductIds: nil, remote: none, products: products).status, .unknown,
            "a mute store does not prove there is no purchase"
        )
    }

    func testStoreAccessCountsSubscriptionsAndRegisteredProducts() async {
        serve(config().replacingOccurrences(of: #""products":{"#, with: #"""
            "products":{"p2":{"type":"non_consumable","appleProductId":"lifetime","entitlements":[]},
            "p3":{"type":"consumable","appleProductId":"coins","entitlements":[]},
            "p4":{"type":"consumable","appleProductId":"pass","entitlements":["pro"]},
            """#))
        let engine = makeEngine { $0.localProductIds = { ["ads.off"] } }
        _ = await engine.waitForStart()
        _ = await engine.runtime?.config.refresh()
        guard let document = engine.runtime?.config.document else { return XCTFail("no config") }
        let cases: [(id: String, renews: Bool, counts: Bool)] = [
            ("ads.off", false, false),
            ("unknown.month", true, true),
            ("lifetime", false, true),
            ("coins", false, false),
            ("coins", true, false),
            ("pass", false, true),
            ("pro.month", true, true),
        ]
        for item in cases {
            let purchase = StorePurchase(productId: item.id, isAutoRenewable: item.renews)
            let counts = await engine.isSubscriberInStore { [purchase] }
            XCTAssertEqual(counts, item.counts, "\(item.id) \(item.renews)")
        }
        let audience = await engine.subscription(document)
        XCTAssertEqual(audience.status, .active, "the audience filter still counts an unregistered product")
    }

    func testActiveConfirmedAfterTheExpiryHoldsForOneHour() {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let remote = SubscriptionStatusResponse(
            hasActiveSubscription: true,
            subscription: TestFactories.makeSubscription(expiresAt: ISO8601DateFormatter().string(from: expiry))
        )
        func status(confirmed: TimeInterval?, now: TimeInterval) -> SubscriptionSnapshot.Status {
            SubscriptionSnapshot.resolve(
                localProductIds: [], remote: remote, products: [:],
                confirmedAt: confirmed.map { expiry.addingTimeInterval($0) }, now: expiry.addingTimeInterval(now)
            ).status
        }
        XCTAssertEqual(status(confirmed: 0, now: 60), .active)
        XCTAssertEqual(status(confirmed: 60, now: 3659), .active)
        XCTAssertEqual(status(confirmed: 60, now: 3660), .inactive)
        XCTAssertEqual(status(confirmed: -60, now: 60), .inactive)
        XCTAssertEqual(status(confirmed: nil, now: 60), .inactive)
        XCTAssertEqual(status(confirmed: -60, now: -30), .active)
    }

    func testUnknownVariantTypeIsNeitherShownNorPreloaded() throws {
        let document = #"""
        {"schemaVersion":1,"campaigns":[{"id":"c","placements":["p"],"audiences":[
          {"id":"a","epoch":1,"variants":[{"id":"v","type":"survey","paywallId":"pw","percentage":100}]}]}]}
        """#
        let config = try XCTUnwrap(PlacementConfigDocument.decode(Data(document.utf8)))
        let suite = "unknown.\(UUID().uuidString)"
        let store = PlacementStore(storage: NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!))
        let snapshot = PlacementSnapshot(
            config: config, distinctId: "u", subscription: SubscriptionSnapshot(),
            context: EvaluationContext(now: 1_800_000_000_000)
        )

        XCTAssertNil(PlacementDecision.match(config.campaigns, snapshot, store))
        XCTAssertTrue(PlacementDecision.preloadCandidates(config.campaigns[0], snapshot, store).isEmpty)
    }
}
