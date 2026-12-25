import XCTest
@testable import PaywalloSDK

/// Preview by QR code (PREVIA.md) with the real engine and session.
@MainActor
final class PaywallPreviewTests: XCTestCase {
    private let token = "Tk9_-" + String(repeating: "Z", count: 43)
    private var link: String { "meuapp://paywallo-preview#t=\(token)" }
    private let presenter = FlowPresenter()
    private let preview = PaywallPreview()
    private var notices: [PaywallNotice] = []
    /// `false`: the app has no window yet.
    private var hasWindow = true

    private func document() -> Data {
        let product = FlowPresenter.productId
        return Data("""
        {"data":{"paywallId":"pw-draft","name":"Rascunho","expiresAt":"2030-01-01T00:00:00.000Z","craftData":"{}",
         "settings":{"presentation":{"style":"modal"},"gating":"non_gated"},
         "productSlots":[{"slot":"primary","productId":"\(product)","isDefault":true}],
         "products":{"\(product)":{"name":"Anual","type":"subscription","appleProductId":"pro.month",
          "googleProductId":null,"entitlements":["pro"]}}}}
        """.utf8)
    }

    /// Engine started and with nothing in flight.
    private func engine(
        _ placements: [String] = ["home"], status: Int = 200, body: Data? = nil, delay: Double = 0
    ) async -> PlacementEngine {
        let answer = (status, body ?? document())
        PaywallFlow.serve(config: PaywallFlow.config(placements.map { ($0, "pw1") })) {
            Thread.sleep(forTimeInterval: delay)
            return answer
        }
        let engine = PaywallFlow.engine(presenter)
        await engine.preload([])
        return engine
    }

    @discardableResult
    private func receive(_ url: String, _ engine: PlacementEngine) -> Task<Void, Never> {
        preview.receive(url, engine: engine, ready: {}, notify: { [weak self] notice in
            guard let self, self.hasWindow else { return false }
            self.notices.append(notice)
            return true
        })
    }

    private func previewRequests() -> [Data] {
        FlowServer.requests().filter { $0.path == "/sdk/v2/paywall-preview" }.map { $0.body }
    }

    private func opened(_ count: Int = 1) async throws -> FlowShow {
        await eventually { self.presenter.shows.count == count }
        let show = try XCTUnwrap(presenter.shows.last)
        await show.render()
        return show
    }

    func testNothingInThePreviewHasAnEffect() async throws {
        let engine = await engine()
        await PaywallFlow.settle(100)
        let before = FlowServer.requests().count
        let occurrences = engine.runtime?.store.state.occurrences
        let task = receive(link, engine)
        let show = try await opened()

        XCTAssertTrue(show.session.isPreview)
        XCTAssertEqual(show.received("paywall").first?["products"]?.arrayValue?.first?["price"], .string("10.00"))
        show.web("page-view", ["pageId": .string("p"), "pageName": .string("n"), "index": .number(0)])
        show.web("purchase", ["productId": .string(FlowPresenter.productId)])
        await PaywallFlow.settle()
        show.web("restore")
        await PaywallFlow.settle()
        show.web("custom-placement", ["name": .string("home")])
        show.web("custom-action", ["name": .string("x")])
        show.web("request-review")
        show.web("open-url", ["url": .string("https://checkout.test/pay")])
        show.web("request-permission", ["permission": .string("notification")])
        show.web("custom-callback", ["callbackId": .string("cb"), "name": .string("validate")])
        show.web("form-response", ["formId": .string("f"), "answers": .object(["a": .string("b")])])
        show.web("set-user-attributes", ["attributes": .object(["plan": .string("vip")])])

        // The shape of `purchaseBlocked` in PREVIA.md; a restore has no product.
        let blocked: [String: JSONValue] = ["isPurchasing": .bool(false), "outcome": .string("cancelled")]
        XCTAssertEqual(show.received("purchaseState"), [
            .object(blocked.merging(["productId": .string(FlowPresenter.productId)]) { $1 }), .object(blocked),
        ])
        XCTAssertEqual(show.received("restoreState"), [.object(["isRestoring": .bool(false)])])
        XCTAssertEqual(show.received("callbackResult"), [
            .object(["callbackId": .string("cb"), "status": .string("unhandled")]),
        ])
        XCTAssertEqual(show.received("permissionResult"), [
            .object(["permission": .string("notification"), "status": .string("unsupported")]),
        ])
        let purchaseNotice = PaywallNotice.previewPurchase.text(language: "pt")
        let actionNotice = PaywallNotice.previewAction.text(language: "pt")
        XCTAssertEqual(show.notices, Array(repeating: purchaseNotice, count: 2) + Array(repeating: actionNotice, count: 5))
        show.web("close")
        await task.value

        XCTAssertEqual(presenter.store.calls, 0)
        XCTAssertEqual(presenter.opened, [])
        XCTAssertTrue(presenter.tracked.isEmpty)
        XCTAssertEqual(FlowServer.requests().count, before + 1)
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(previewRequests().first))
        XCTAssertEqual(body, ["token": token])
        XCTAssertEqual(engine.runtime?.store.state.occurrences, occurrences)
        XCTAssertEqual(engine.runtime?.store.state.views, 0)
        XCTAssertEqual(notices, [])
        engine.stop()
    }

    func testTheSameLinkOpensOnceAndAgainAfterClosing() async throws {
        let engine = await engine()
        let first = receive(link, engine)
        receive(link, engine)
        let show = try await opened()
        await receive(link, engine).value
        XCTAssertEqual(previewRequests().count, 1)
        XCTAssertEqual(notices, [])
        show.web("close")
        await first.value

        let second = receive(link, engine)
        let again = try await opened(2)
        XCTAssertEqual(previewRequests().count, 2)
        again.web("close")
        await second.value
        engine.stop()
    }

    func testItOpensWithoutPricesWhenTheStoreFailsOrStaysSilent() async throws {
        presenter.previewPricesMs = 100
        for (index, products) in [[String](), nil].enumerated() {
            presenter.storeProducts = products
            let engine = await engine()
            let task = receive(link, engine)
            let show = try await opened(index + 1)
            let product = show.received("paywall").first?["products"]?.arrayValue?.first
            XCTAssertEqual(product?["storeProductId"], .string("pro.month"))
            XCTAssertNil(product?["price"])
            show.web("close")
            await task.value
            engine.stop()
        }
    }

    func testWarnings() async {
        let empty = Data(#"{"data":{}}"#.utf8)
        let answers: [(status: Int, body: Data?, notice: PaywallNotice)] = [
            (404, nil, .previewInvalid), (429, nil, .previewUnavailable), (503, nil, .previewUnavailable),
            (200, empty, .previewUnavailable),
        ]
        for answer in answers {
            notices = []
            let engine = await engine(status: answer.status, body: answer.body)
            await receive(link, engine).value
            XCTAssertEqual(notices, [answer.notice], "\(answer.status)")
            XCTAssertEqual(previewRequests().count, 1, "no retry")
            XCTAssertFalse(engine.isPreviewActive)
            engine.stop()
        }

        notices = []
        let healthy = await engine()
        await receive("meuapp://paywallo-preview#t=curto", healthy).value
        XCTAssertEqual(notices, [.previewInvalid])
        XCTAssertEqual(previewRequests().count, 0)
        XCTAssertEqual(presenter.shows.count, 0)
        healthy.stop()
    }

    /// Cold start: the answer may arrive before the window.
    func testTheNoticeWaitsForTheWindow() async {
        let engine = await engine(status: 404)
        for url in [link, "meuapp://paywallo-preview#t=curto"] {
            notices = []
            hasWindow = false
            let task = receive(url, engine)
            await PaywallFlow.settle(200)
            XCTAssertEqual(notices, [])

            hasWindow = true
            await task.value
            XCTAssertEqual(notices, [.previewInvalid])
        }

        hasWindow = false
        preview.noticeTimeoutMs = 100
        await receive(link, engine).value
        XCTAssertEqual(notices, [.previewInvalid], "gives up in the end")
        engine.stop()
    }

    func testAnOpenPaywallOfTheAppRefusesThePreview() async throws {
        let engine = await engine()
        let registered = engine.register(PlacementCall(placement: "home"))
        _ = try await opened()

        await receive(link, engine).value

        XCTAssertEqual(notices, [.previewBusy])
        XCTAssertEqual(presenter.shows.count, 1)
        engine.dismiss()
        await registered.value
        engine.stop()
    }

    func testThePreviewGivesWayToThePaywallOfTheApp() async throws {
        let engine = await engine()
        let task = receive(link, engine)
        let draft = try await opened()

        // Nothing to show: the preview stays.
        await engine.register(PlacementCall(placement: "other")).value
        XCTAssertFalse(draft.isGone)

        let registered = engine.register(PlacementCall(placement: "home"))
        let paywall = try await opened(2)
        XCTAssertTrue(draft.isGone)
        XCTAssertFalse(paywall.session.isPreview)
        await task.value
        XCTAssertEqual(notices, [])
        engine.dismiss()
        await registered.value
        engine.stop()
    }

    func testNoAutomaticPaywallInFrontOfThePreview() async throws {
        let engine = await engine(["deepLink_open"])
        let task = receive(link, engine)
        _ = try await opened()

        await engine.fire("deepLink_open").value

        XCTAssertEqual(presenter.shows.count, 1)
        engine.dismiss()
        await task.value
        XCTAssertFalse(engine.isPreviewActive)
        engine.stop()
    }

    func testDismissOrStopWhileLoadingOpensNothing() async {
        for stops in [false, true] {
            let engine = await engine(delay: 0.2)
            let task = receive(link, engine)
            await eventually { self.previewRequests().count == 1 }

            if stops { preview.stop() } else { engine.dismiss() }
            await task.value

            XCTAssertEqual(presenter.shows.count, 0)
            XCTAssertEqual(notices, [])
            engine.stop()
        }
    }

    // MARK: - Link

    func testWhichLinksArePreviews() {
        for url in [link, "exp+app://PAYWALLO-PREVIEW/#t=\(token)", "a://paywallo-preview"] {
            XCTAssertTrue(PreviewLink.matches(url), url)
        }
        for url in ["meuapp://paywallo-preview-x#t=1", "meuapp://promo?x=paywallo-preview", "https://app.test/paywallo-preview"] {
            XCTAssertFalse(PreviewLink.matches(url), url)
        }
    }

    func testTheTokenComesFromTheFragment() {
        XCTAssertEqual(PreviewLink.token("a://paywallo-preview#t=\(token)"), token)
        XCTAssertEqual(PreviewLink.token("a://paywallo-preview#s=a&t=\(token)"), token)
        let bad = ["", "#t=", "#t=\(token.dropFirst())", "#t=\(token)x", "#t=" + String(repeating: "%", count: 48), "?t=\(token)"]
        for tail in bad { XCTAssertNil(PreviewLink.token("a://paywallo-preview\(tail)"), tail) }
    }

    func testThePreviewLinkIsNotAttribution() throws {
        let url = "a://paywallo-preview?utm_source=x&fbclid=y#t=\(token)"
        XCTAssertNil(MetaBridge.parseDeferredAppLink(url))
        let capture = DeepLinkAttributionCapture(attributionTracker: AttributionTracker.shared)
        XCTAssertNil(capture.parseAttributionFromUrl(try XCTUnwrap(URL(string: url))))
    }
}
