import XCTest
@testable import PaywalloSDK

/// Server of the flow tests.
final class FlowServer: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> (Int, Data))?
    private static var seen: [(path: String, body: Data)] = []

    static func serve(_ handler: @escaping (URLRequest) -> (Int, Data)) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
        seen = []
    }

    static func requests() -> [(path: String, body: Data)] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = Self.body(of: request)
        Self.lock.lock()
        Self.seen.append((request.url?.path ?? "", body))
        let handler = Self.handler
        Self.lock.unlock()
        let (status, data) = handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession hands the body to a protocol as a stream.
    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}

/// The Keychain does not answer an unsigned test process.
final class MemoryStorage: NativeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    private func access(_ key: String, _ change: (inout String?) -> Void = { _ in }) -> String? {
        lock.lock()
        defer { lock.unlock() }
        change(&values[key])
        return values[key]
    }

    override func secureGet(_ key: String) async -> String? { access(key) }

    override func secureSet(_ key: String, value: String) async -> Bool {
        _ = access(key) { $0 = value }
        return true
    }

    override func secureRemove(_ key: String) async -> Bool {
        _ = access(key) { $0 = nil }
        return true
    }

    static func make() -> MemoryStorage {
        let suite = "memory.\(UUID().uuidString)"
        return MemoryStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
    }
}

/// The store sheet, answered by the test.
@MainActor
final class FlowStore {
    private var buying: CheckedContinuation<PaywallPurchaseStatus, Never>?
    private var restoring: CheckedContinuation<Bool, Never>?
    var approve: ((String) -> Void)?
    private(set) var calls = 0

    var isAsked: Bool { buying != nil || restoring != nil }

    func purchase() async -> PaywallPurchaseStatus {
        calls += 1
        return await withCheckedContinuation { buying = $0 }
    }

    func restore() async -> Bool {
        calls += 1
        return await withCheckedContinuation { restoring = $0 }
    }

    func answer(_ status: PaywallPurchaseStatus) {
        buying?.resume(returning: status)
        buying = nil
    }

    func answerRestore(_ restored: Bool) {
        restoring?.resume(returning: restored)
        restoring = nil
    }

    func release() {
        answer(.cancelled)
        answerRestore(false)
    }
}

/// One paywall on the fake screen, driven by a real `PaywallPresentationSession`.
@MainActor
final class FlowShow: PaywallSurface {
    let request: PresentRequest
    private(set) var messages: [JSONValue] = []
    private(set) var notices: [String] = []
    private(set) var isGone = false
    private(set) var banners: [String] = []
    /// One per time the test sheet was shown: whether it offered the free trial.
    private(set) var asked: [Bool] = []
    /// What the tester taps, in order; then cancels.
    var choices: [TestPurchaseChoice] = []
    fileprivate(set) var session: PaywallPresentationSession!

    init(_ request: PresentRequest) {
        self.request = request
    }

    func inject(_ script: String) {
        guard let start = script.range(of: "var d=")?.upperBound, let end = script.range(of: ",a=0;")?.lowerBound,
              let message = try? JSONDecoder().decode(JSONValue.self, from: Data(script[start..<end].utf8))
        else { return XCTFail("unreadable script: \(script)") }
        messages.append(message)
    }

    func reveal() {}
    func reload() {}
    func notify(_ message: String) { notices.append(message) }
    func showSurvey(_ survey: Survey, labels: SurveyLabels) {}
    func showTestBanner(_ text: String) { banners.append(text) }
    func dismiss() async { isGone = true }

    func askTestPurchase(_ labels: TestModeLabels, hasTrial: Bool) async -> TestPurchaseChoice {
        asked.append(hasTrial)
        return choices.isEmpty ? .cancel : choices.removeFirst()
    }

    /// `data` of every message of this type the page received.
    func received(_ type: String) -> [JSONValue] {
        messages.filter { $0["type"] == .string(type) }.compactMap { $0["data"] }
    }

    func web(_ type: String, _ payload: [String: JSONValue] = [:]) {
        let message: JSONValue = .object([
            "id": .string(UUID().uuidString), "type": .string(type), "payload": .object(payload),
        ])
        session.handle(String(decoding: try! JSONEncoder().encode(message), as: UTF8.self))
    }

    /// The two `ready` of the renderer.
    func render() async {
        web("ready")
        await eventually { !self.received("paywall").isEmpty }
        web("ready")
    }
}

/// Presenter of the tests: the screen is fake, the presentation session is the real one.
@MainActor
final class FlowPresenter: PlacementPresenting {
    static let productId = "11111111-1111-4111-8111-111111111111"

    let store = FlowStore()
    var closeTimeoutMs = 15_000
    var callbackTimeoutMs = 10_000
    var previewPricesMs = 5_000
    var permission = "granted"
    /// `nil`: the store never answers.
    var storeProducts: [String]? = ["pro.month"]
    var isAvailable = true
    var user = ""
    var testMode = TestMode(storage: MemoryStorage.make())
    var trialReminders = TrialReminders(storage: MemoryStorage.make())
    var startedTrial: StartedTrial?
    var trialPeriod: String?
    /// What reached the store, the ledger of purchases or the server.
    private(set) var realCalls: [String] = []
    private(set) var tracked: [(name: String, properties: [String: AnyCodable])] = []
    private(set) var shows: [FlowShow] = []
    private(set) var opened: [String] = []
    private var current: FlowShow?

    var isPresenting: Bool { current != nil }
    var isBusy: Bool { current?.session.isBusy ?? false }
    var isPreviewing: Bool { current?.session.isPreview ?? false }

    func begin(_ request: PresentRequest, _ events: PresentEvents) -> FlowShow {
        let show = FlowShow(request)
        show.session = PaywallPresentationSession(
            request: request, events: events, surface: show, dependencies: dependencies()
        )
        shows.append(show)
        return show
    }

    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome {
        let show = begin(request, events)
        current = show
        let outcome = await show.session.run()
        current = nil
        return outcome
    }

    func preload(_ request: PresentRequest) async {}
    func dismiss() { current?.session.finish(.programmatic) }
    func dropSurvey() { current?.session.dropSurvey() }

    func closePreview() async {
        guard let preview = current, preview.session.isPreview else { return }
        preview.session.finish(.programmatic)
        await eventually { self.current !== preview }
    }

    private func dependencies() -> PresentationDependencies {
        let store = store
        let user = user
        let startedTrial = startedTrial
        let trialPeriod = trialPeriod
        let called: (String) -> Void = { [weak self] name in
            MainActor.assertOnMain { self?.realCalls.append(name) }
        }
        let products = storeProducts?.map { id in
            StoreProductInfo(product: Product(
                productId: id, title: "Pro", description: "", price: "10.00", priceValue: 10,
                currency: "BRL", localizedPrice: "R$ 10", type: .subscription
            ), isEligibleForIntro: false, trialPeriod: trialPeriod)
        }
        let permission = permission
        var dependencies = PresentationDependencies(
            loadStoreProducts: { _ in
                if let products { return products }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return []
            },
            purchase: { _, _, _, _ in await store.purchase() },
            restore: { _ in await store.restore() },
            abandonPurchase: { called("abandon") },
            purchaseReceived: { _, _ in called("received") },
            onPurchaseApproved: { observer in
                called("watch")
                MainActor.assertOnMain { store.approve = { observer($0, "") } }
                return { MainActor.assertOnMain { store.approve = nil } }
            },
            track: { [weak self] name, properties in
                MainActor.assertOnMain { self?.tracked.append((name, properties)) }
            },
            requestPermission: { _ in permission },
            language: { ("pt-BR", "pt-BR") }
        )
        dependencies.distinctId = { user }
        dependencies.testMode = testMode
        dependencies.trialReminders = trialReminders
        dependencies.startedTrial = { _ in startedTrial }
        dependencies.openURL = { [weak self] url, _ in self?.opened.append(url) }
        dependencies.closeTimeoutMs = closeTimeoutMs
        dependencies.callbackTimeoutMs = callbackTimeoutMs
        dependencies.previewPricesMs = previewPricesMs
        return dependencies
    }
}

@MainActor
enum PaywallFlow {
    static func request(
        paywallId: String = "pw1", context: JSONValue = .object([:]), surveys: [Survey] = [],
        tracking: PresentRequest.Tracking = .init(placement: "p", campaignId: "c", audienceId: "a", epoch: 1, variantId: "v")
    ) -> PresentRequest {
        PresentRequest(
            paywallId: paywallId,
            versionId: "v1",
            craftData: "{}",
            settings: .object([:]),
            productSlots: [ProductSlot(slot: "primary", productId: FlowPresenter.productId, isDefault: true)],
            products: [(id: FlowPresenter.productId, product: ConfigProduct(
                name: "Pro", type: "subscription", appleProductId: "pro.month", googleProductId: nil, entitlements: nil
            ))],
            context: context,
            tracking: tracking,
            surveys: surveys
        )
    }

    static func events() -> PresentEvents {
        PresentEvents(
            onVisible: {}, onCustomAction: { _ in }, onCustomPlacement: { _, _ in },
            onUserAttributes: { _ in }, onPurchaseProblem: { _, _ in }
        )
    }

    /// Campaigns of one audience each: placement name → paywall id.
    static func config(_ campaigns: [(placement: String, paywallId: String)], surveys: JSONValue = .array([])) -> Data {
        let settings: JSONValue = .object(["gating": .string("non_gated"), "presentation": .object(["style": .string("modal")])])
        var paywalls: [String: JSONValue] = [:]
        for paywallId in Set(campaigns.map { $0.paywallId }) {
            paywalls[paywallId] = .object([
                "versionId": .string(UUID().uuidString),
                "settings": settings,
                "productSlots": .array([.object([
                    "slot": .string("primary"), "productId": .string(FlowPresenter.productId), "isDefault": .bool(true),
                ])]),
                "surveys": paywallId == "pw1" ? surveys : .array([]),
            ])
        }
        let list = campaigns.enumerated().map { index, campaign -> JSONValue in
            let variant: JSONValue = .object([
                "id": .string("v\(index)"), "type": .string("paywall"),
                "paywallId": .string(campaign.paywallId), "percentage": .number(100),
            ])
            let audience: JSONValue = .object([
                "id": .string("a\(index)"), "epoch": .number(1), "variants": .array([variant]),
            ])
            return .object([
                "id": .string("c\(index)"), "placements": .array([.string(campaign.placement)]),
                "audiences": .array([audience]),
            ])
        }
        return try! JSONEncoder().encode(JSONValue.object([
            "schemaVersion": .number(1),
            "campaigns": .array(list),
            "paywalls": .object(paywalls),
            "products": .object([FlowPresenter.productId: .object([
                "name": .string("Pro"), "type": .string("subscription"),
                "appleProductId": .string("pro.month"), "entitlements": .array([.string("pro")]),
            ])]),
        ]))
    }

    static func serve(config: Data, preview: @escaping () -> (Int, Data) = { (404, Data()) }) {
        FlowServer.serve { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/paywall-config") { return (200, config) }
            if path.hasSuffix("/paywall-preview") { return preview() }
            if path.contains("/paywall-content/") { return (200, Data(#"{"craftData":"{}"}"#.utf8)) }
            return (200, Data(#"{"assignments":[]}"#.utf8))
        }
    }

    static func engine(
        _ presenter: FlowPresenter,
        distinctId: @escaping () -> String = { "user-1" },
        configure: (inout PlacementDependencies) -> Void = { _ in }
    ) -> PlacementEngine {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FlowServer.self]
        let http = HttpClient(
            baseUrl: "https://api.test.com",
            retryConfig: RetryConfig(maxRetries: 0),
            session: URLSession(configuration: configuration)
        )
        let suite = "flow.\(UUID().uuidString)"
        var dependencies = PlacementDependencies(
            api: ApiClient(httpClient: http, appKey: "pk_test"), distinctId: distinctId, track: { _, _, _ in }
        )
        dependencies.storage = NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
        dependencies.contentDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        configure(&dependencies)
        let engine = PlacementEngine(readyTimeoutMs: 2000)
        engine.start(dependencies, presenter: presenter)
        return engine
    }

    /// Time for what was already started to land.
    static func settle(_ milliseconds: UInt64 = 40) async {
        try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }
}

@MainActor
func eventually(
    _ condition: @MainActor () -> Bool, _ message: String = "timeout", file: StaticString = #filePath, line: UInt = #line
) async {
    for _ in 0..<800 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail(message, file: file, line: line)
}
