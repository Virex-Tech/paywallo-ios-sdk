import XCTest
@testable import PaywalloSDK

@MainActor
private final class FakeSurface: PaywallSurface {
    var scripts: [String] = []
    var notices: [String] = []
    var revealed = 0
    var reloads = 0
    var dismissed = false

    func inject(_ script: String) { scripts.append(script) }
    func reveal() { revealed += 1 }
    func reload() { reloads += 1 }
    func notify(_ message: String) { notices.append(message) }
    func showSurvey(_ survey: Survey, labels: SurveyLabels) {}
    func showTestBanner(_ text: String) {}
    func askTestPurchase(_ labels: TestModeLabels, hasTrial: Bool) async -> TestPurchaseChoice { .cancel }
    func dismiss() async { dismissed = true }
}

@MainActor
final class PaywallPresentationSessionTests: XCTestCase {
    private var surface = FakeSurface()
    private var events: [(String, [String: AnyCodable])] = []
    private var problems: [String] = []
    private var bought: [String] = []
    private var approve: ((String) -> Void)?
    private var approveAs: ((String, String?) -> Void)?
    private var user = ""
    private var receivedFrom: [String?] = []
    private var purchaseStatus = PaywallPurchaseStatus.purchased
    private var restores = false
    private var restoredOn: Set<String>?
    private var storeHasProduct = true
    private var timeoutMs = 10_000
    private var deadline: Date?
    private var store: CheckedContinuation<Void, Never>?
    private var holdPurchase = false
    private var holdRestore = false
    private var closeTimeoutMs = 15_000
    private var abandoned = 0
    private var received: [String] = []
    private var finished: [Bool] = []
    private var appleProductId: String? = "pro.month"
    private var awaitedProductId: String?

    private func start() -> (PaywallPresentationSession, Task<CloseOutcome, Never>) {
        var request = PresentRequest(
            paywallId: "pw1",
            versionId: "v1",
            craftData: "{\"a\":\"</script>\"}",
            settings: .object([:]),
            productSlots: [ProductSlot(slot: "primary", productId: "uuid-1", isDefault: true)],
            products: [("uuid-1", ConfigProduct(
                name: "Pro", type: "subscription", appleProductId: appleProductId, googleProductId: nil, entitlements: nil
            ))],
            context: .object([:]),
            tracking: .init(placement: "p", campaignId: "c", audienceId: "a", epoch: 1, variantId: "v")
        )
        request.deadline = deadline
        request.awaitedProductId = awaitedProductId
        var dependencies = PresentationDependencies(
            loadStoreProducts: { [storeHasProduct] _ in
                guard storeHasProduct else { return [] }
                return [StoreProductInfo(product: Product(
                    productId: "pro.month", title: "Pro", description: "", price: "10.00", priceValue: 10,
                    currency: "BRL", localizedPrice: "R$ 10", type: .subscription, freeTrialPeriod: "7 dias"
                ), isEligibleForIntro: true)]
            },
            purchase: { [weak self] storeId, _, _, _ in
                if await MainActor.run(body: { self?.holdPurchase == true }) {
                    await withCheckedContinuation { continuation in
                        Task { @MainActor in self?.store = continuation }
                    }
                }
                return await MainActor.run {
                    self?.bought.append(storeId)
                    return self?.purchaseStatus ?? .failed
                }
            },
            restore: { [weak self, restores] storeIds in
                await MainActor.run { () -> Void in self?.restoredOn = storeIds }
                if await MainActor.run(body: { self?.holdRestore == true }) {
                    await withCheckedContinuation { continuation in
                        Task { @MainActor in self?.store = continuation }
                    }
                }
                return restores
            },
            onPurchaseApproved: { [weak self] observer in
                MainActor.assertOnMain {
                    self?.approve = { observer($0, "") }
                    self?.approveAs = observer
                }
                return {}
            },
            track: { [weak self] name, properties in
                MainActor.assertOnMain { self?.events.append((name, properties)) }
            },
            language: { ("pt-BR", "pt-BR") },
            loadTimeoutMs: timeoutMs
        )
        dependencies.closeTimeoutMs = closeTimeoutMs
        dependencies.abandonPurchase = { [weak self] in
            MainActor.assertOnMain { self?.abandoned += 1 }
        }
        dependencies.purchaseReceived = { [weak self] storeId, buyer in
            MainActor.assertOnMain {
                self?.received.append(storeId)
                self?.receivedFrom.append(buyer)
            }
        }
        dependencies.distinctId = { [weak self] in
            var id = ""
            MainActor.assertOnMain { id = self?.user ?? "" }
            return id
        }
        var events = PresentEvents(
            onVisible: {}, onCustomAction: { _ in }, onCustomPlacement: { _, _ in },
            onUserAttributes: { _ in },
            onPurchaseProblem: { [weak self] placement, _ in self?.problems.append(placement) }
        )
        events.onFinish = { [weak self] in self?.finished.append($0) }
        let session = PaywallPresentationSession(
            request: request,
            events: events,
            surface: surface,
            dependencies: dependencies
        )
        return (session, Task { await session.run() })
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timeout", file: file, line: line)
    }

    private func message(_ type: String, id: String = UUID().uuidString, payload: String = "{}") -> String {
        #"{"id":"\#(id)","type":"\#(type)","payload":\#(payload)}"#
    }

    private func open(_ session: PaywallPresentationSession) async {
        session.handle(message("ready"))
        await until { surface.scripts.count == 2 }
        session.handle(message("ready"))
    }

    private func closeEvents() -> [String] {
        events.filter { ($0.1["type"]?.value as? String) == "closed" }.compactMap { $0.1["reason"]?.value as? String }
    }

    func testDataOnceThenVisibleThenDeclineEvents() async {
        let (session, result) = start()
        await open(session)
        session.handle(message("ready"))

        XCTAssertEqual(surface.scripts.count, 2)
        XCTAssertTrue(surface.scripts[1].contains("\"storeProductId\":\"pro.month\""))
        XCTAssertTrue(surface.scripts[1].contains("\"productId\":\"uuid-1\""))
        XCTAssertFalse(surface.scripts[1].contains("</script>"))
        session.handle(message("close"))
        let outcome = await result.value
        XCTAssertEqual(outcome, .declined)
        XCTAssertTrue(surface.dismissed)
        XCTAssertEqual(events.map(\.0), ["paywall", "paywall", "$paywall_decline"])
        XCTAssertEqual(closeEvents(), ["dismissed"])
    }

    func testRepeatedIdIsDiscarded() async {
        let (session, result) = start()
        await open(session)
        let page = message("page-view", id: "same", payload: #"{"pageId":"1","pageName":"n","index":0}"#)
        session.handle(page)
        session.handle(page)
        XCTAssertEqual(events.filter { $0.0 == "$paywall_page_view" }.count, 1)
        session.finish(.programmatic)
        _ = await result.value
        XCTAssertEqual(events.filter { $0.0 == "$paywall_decline" }.count, 0)
    }

    func testPurchaseTranslatesTheUuidAndCloses() async {
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(bought, ["pro.month"])
        XCTAssertEqual(received, ["pro.month"])
        XCTAssertEqual(closeEvents(), ["purchased"])
    }

    func testPendingStaysOpenUntilApproved() async {
        purchaseStatus = .pending
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { surface.notices.count == 1 }
        XCTAssertFalse(surface.dismissed)
        // Never tapped on this paywall: it does not take it.
        approve?("coins")
        approve?("pro.month")
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(received, ["pro.month"])
    }

    /// Ask to Buy of a user, approved after `reset()` over the paywall of the next one.
    func testTheApprovalOfAnotherUserDoesNotCloseThisPaywall() async {
        user = "b"
        purchaseStatus = .cancelled
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { surface.scripts.last?.contains("\"outcome\"") == true }

        approveAs?("pro.month", "a")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(surface.dismissed)
        XCTAssertTrue(received.isEmpty)

        approveAs?("pro.month", "b")
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(receivedFrom, ["b"])
    }

    /// The id changes with the paywall open, with or without another tap after it.
    func testTheSamePaywallClosesAfterTheIdChanges() async {
        for tapsAgain in [false, true] {
            surface = FakeSurface()
            receivedFrom = []
            user = "a"
            purchaseStatus = .pending
            let (session, result) = start()
            await open(session)
            session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
            await until { surface.notices.count == 1 }
            user = "b"
            if tapsAgain {
                purchaseStatus = .cancelled
                session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
                await until { surface.scripts.last?.contains("\"cancelled\"") == true }
            }

            approveAs?("pro.month", "a")

            let outcome = await result.value
            XCTAssertEqual(outcome, .purchased)
            XCTAssertEqual(receivedFrom, ["a"])
        }
    }

    func testAChargeAfterACancelClosesAsPurchased() async {
        for status in [PaywallPurchaseStatus.cancelled, .failed] {
            surface = FakeSurface()
            approve = nil
            purchaseStatus = status
            let (session, result) = start()
            await open(session)
            session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
            await until { surface.scripts.last?.contains("\"outcome\"") == true }

            approve?("pro.month")

            let outcome = await result.value
            XCTAssertEqual(outcome, .purchased)
        }
    }

    func testTheOfferOverACancelledPurchaseClosesWhenItIsCharged() async {
        awaitedProductId = "pro.month"
        let (session, result) = start()
        await open(session)
        await until { approve != nil }

        approve?("pro.month")

        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
    }

    func testTheOfferOverACancelledPurchaseClosesAsARestoreWhenItWasAlreadyOwned() async {
        awaitedProductId = "pro.month"
        purchaseStatus = .restored
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))

        let outcome = await result.value
        XCTAssertEqual(outcome, .restored)
        XCTAssertEqual(closeEvents(), ["restored"])
        // The approval of the first attempt, if it comes later, changes nothing.
        approve?("pro.month")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(closeEvents(), ["restored"])
    }

    func testCancelledAndFailedReportTheAutomaticPlacements() async {
        purchaseStatus = .cancelled
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { problems == ["transaction_abandon"] }
        XCTAssertEqual(surface.notices, [])
        purchaseStatus = .failed
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { problems == ["transaction_abandon", "transaction_fail"] }
        XCTAssertEqual(surface.notices.count, 1)
        session.handle(message("close"))
        _ = await result.value
    }

    func testEmptyRestoreStaysOpenWithNotice() async {
        let (session, result) = start()
        await open(session)
        session.handle(message("restore"))
        await until { !surface.notices.isEmpty }
        XCTAssertEqual(surface.notices, [PaywallNotice.restoreEmpty.text(language: "pt")])
        XCTAssertEqual(restoredOn, ["pro.month"], "a one-time purchase only counts on the paywall that sells it")
        XCTAssertFalse(surface.dismissed)
        session.handle(message("close"))
        _ = await result.value
    }

    func testNoSecondReadyIsLoadFailedWithoutEvents() async {
        timeoutMs = 50
        let (_, result) = start()
        let outcome = await result.value
        XCTAssertEqual(outcome, .loadFailed)
        XCTAssertEqual(events.count, 0)
    }

    func testNoStoreProductIsLoadFailed() async {
        storeHasProduct = false
        let (session, result) = start()
        session.handle(message("ready"))
        let outcome = await result.value
        XCTAssertEqual(outcome, .loadFailed)
    }

    func testRendererDeathReloadsOnceThenFails() async {
        let (session, result) = start()
        await open(session)
        session.crashed()
        XCTAssertEqual(surface.reloads, 1)
        session.crashed()
        let outcome = await result.value
        XCTAssertEqual(outcome, .loadFailed)
    }

    func testDismissDuringAPurchaseWaitsForTheStoreAndKeepsTheSale() async {
        holdPurchase = true
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { store != nil }

        session.finish(.programmatic)
        XCTAssertFalse(surface.dismissed)
        store?.resume()

        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
    }

    func testDismissDuringACancelledPurchaseClosesAfterTheStoreAnswers() async {
        holdPurchase = true
        purchaseStatus = .cancelled
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { store != nil }

        session.finish(.programmatic)
        store?.resume()

        let outcome = await result.value
        XCTAssertEqual(outcome, .programmatic)
        XCTAssertTrue(problems.isEmpty)
    }

    func testTheDeadlineOfTheDownloadBoundsTheWaitForReady() async {
        deadline = Date().addingTimeInterval(0.1)
        let began = Date()
        let (_, result) = start()

        let outcome = await result.value

        XCTAssertEqual(outcome, .loadFailed)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }

    func testCloseDoesNotWaitForeverForTheStore() async {
        holdPurchase = true
        closeTimeoutMs = 100
        let (session, result) = start()
        await open(session)
        session.handle(message("purchase", payload: #"{"productId":"uuid-1"}"#))
        await until { store != nil }

        session.finish(.declined)
        await until { surface.dismissed }

        let outcome = await result.value
        XCTAssertEqual(outcome, .declined)
        XCTAssertEqual(abandoned, 1)
        XCTAssertEqual(finished, [true])
        store?.resume()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(closeEvents(), ["dismissed"])
        XCTAssertTrue(received.isEmpty, "paid with the paywall gone: the next tap gets it")
    }

    func testCloseDoesNotWaitForeverForARestore() async {
        holdRestore = true
        closeTimeoutMs = 100
        let (session, result) = start()
        await open(session)
        session.handle(message("restore"))
        await until { store != nil }

        session.finish(.programmatic)
        await until { surface.dismissed }

        let outcome = await result.value
        XCTAssertEqual(outcome, .programmatic)
        XCTAssertEqual(abandoned, 0, "no purchase to give up on")
        store?.resume()
    }

    func testDismissDuringAnEmptyRestoreClosesWhenItEnds() async {
        holdRestore = true
        let (session, result) = start()
        await open(session)
        session.handle(message("restore"))
        await until { store != nil }

        session.finish(.programmatic)
        XCTAssertFalse(surface.dismissed)
        store?.resume()
        await until { surface.dismissed }

        let outcome = await result.value
        XCTAssertEqual(outcome, .programmatic)
        XCTAssertEqual(surface.notices, [])
    }

    func testPaywallWithoutAppleProductsOpens() async {
        appleProductId = nil
        storeHasProduct = false
        let (session, result) = start()

        await open(session)

        XCTAssertEqual(surface.revealed, 1)
        session.finish(.programmatic)
        _ = await result.value
    }

    // MARK: - Products

    func testPerPeriodPricesAreLeftToTheRenderer() {
        let info = StoreProductInfo(product: Product(
            productId: "pro.month", title: "Pro", description: "", price: "10.00", priceValue: 10,
            currency: "BRL", localizedPrice: "R$ 10", type: .subscription, subscriptionPeriod: "P1M",
            pricePerMonth: "R$ 10", pricePerWeek: "R$ 2", pricePerDay: "R$ 0"
        ), isEligibleForIntro: false)

        let fields = built(info, introOffer: "automatic")

        XCTAssertEqual(fields["priceValue"], .number(10))
        XCTAssertNil(fields["pricePerDay"])
        XCTAssertNil(fields["pricePerWeek"])
        XCTAssertNil(fields["pricePerMonth"])
    }

    private func built(_ info: StoreProductInfo, introOffer: String) -> [String: JSONValue] {
        let entry: (id: String, product: ConfigProduct) = ("uuid-1", ConfigProduct(
            name: "Pro", type: "subscription", appleProductId: "pro.month", googleProductId: nil, entitlements: nil
        ))
        let products = PaywallProductsBuilder.build([entry], store: [info], introOffer: introOffer)
        return products.products.first?.objectValue ?? [:]
    }

    private func storeProduct(eligible: Bool) -> StoreProductInfo {
        StoreProductInfo(product: Product(
            productId: "pro.month", title: "Pro", description: "", price: "10.00", priceValue: 10,
            currency: "BRL", localizedPrice: "R$ 10", type: .subscription, freeTrialPeriod: "3 dias"
        ), isEligibleForIntro: eligible)
    }

    func testTrialReachesTheRendererAsIsoAndOnlyWhenEligible() {
        var eligible = storeProduct(eligible: true)
        eligible.trialPeriod = "P3D"
        eligible.trialDays = 3
        var ineligible = eligible
        ineligible.isEligibleForIntro = false

        XCTAssertEqual(built(eligible, introOffer: "automatic")["freeTrialPeriod"], .string("P3D"))
        XCTAssertNil(built(ineligible, introOffer: "automatic")["freeTrialPeriod"])
        XCTAssertEqual(built(ineligible, introOffer: "always")["freeTrialPeriod"], .string("P3D"))
        XCTAssertNil(built(eligible, introOffer: "never")["freeTrialPeriod"])
    }

    func testPaidIntroductoryOfferIsFilled() {
        var info = storeProduct(eligible: true)
        info.introductoryPrice = "R$ 1,90"
        info.introductoryPriceValue = 1.9

        let fields = built(info, introOffer: "automatic")

        XCTAssertEqual(fields["introductoryPrice"], .string("R$ 1,90"))
        XCTAssertEqual(fields["introductoryPriceValue"], .number(1.9))
        XCTAssertNil(fields["freeTrialPeriod"])
    }

    func testOpenUrlPolicyAndOrigin() throws {
        func url(_ value: String) throws -> URL { try XCTUnwrap(URL(string: value)) }
        for value in ["https://a.com", "mailto:a@b.com", "itms-apps://x", "market://x", "myapp://x"] {
            XCTAssertTrue(PaywallURLPolicy.canOpen(try url(value), appSchemes: ["myapp"]), value)
        }
        for value in ["http://a.com", "javascript:alert(1)", "data:text/html,x", "tel:1", "other://x", "file:///a"] {
            XCTAssertFalse(PaywallURLPolicy.canOpen(try url(value), appSchemes: ["myapp", "http", "file"]), value)
        }
        let origin = try url("https://paywallo.com.br/paywall/1")
        XCTAssertTrue(PaywallURLPolicy.sameOrigin(try url("https://paywallo.com.br:443/x"), origin))
        XCTAssertFalse(PaywallURLPolicy.sameOrigin(try url("https://evil.paywallo.com.br/x"), origin))
        XCTAssertFalse(PaywallURLPolicy.sameOrigin(try url("http://paywallo.com.br/x"), origin))
    }
}

extension MainActor {
    /// The engine and the session only call these closures on the main thread.
    static func assertOnMain(_ work: @MainActor () -> Void) {
        precondition(Thread.isMainThread)
        withoutActuallyEscaping(work) { unsafeBitCast($0, to: (() -> Void).self)() }
    }
}
