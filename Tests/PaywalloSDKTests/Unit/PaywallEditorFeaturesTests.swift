import UserNotifications
import XCTest
@testable import PaywalloSDK

/// Callbacks, purchases that stay open and surveys: what the shared vectors do not cover.
@MainActor
final class PaywallEditorFeaturesTests: XCTestCase {
    private let presenter = FlowPresenter()
    private let purchase: [String: JSONValue] = [
        "productId": .string(FlowPresenter.productId), "closeOnSuccess": .bool(false),
    ]
    private let callback: [String: JSONValue] = [
        "callbackId": .string("cb"), "name": .string("validate_coupon"),
        "variables": .object(["coupon": .string("X"), "tries": .number(2)]),
    ]

    private func begin(
        _ request: PresentRequest, _ events: PresentEvents
    ) -> (show: FlowShow, result: Task<CloseOutcome, Never>) {
        let show = presenter.begin(request, events)
        return (show, Task { await show.session.run() })
    }

    private func survey(_ showOn: String = "close", showClose: Bool = true) -> [Survey] {
        Survey.parse(.array([.object([
            "id": .string("s"), "showOn": .string(showOn), "title": .string("t"),
            "options": .array((1...20).map { .object(["id": .string("o\($0)"), "title": .string("\($0)")]) }),
            "allowOther": .bool(true), "showClose": .bool(showClose), "percentage": .number(100),
        ])]))
    }

    private func surveyEvents() -> PresentEvents {
        var events = PaywallFlow.events()
        events.claimSurvey = { _ in true }
        return events
    }

    // MARK: - Callbacks

    func testTheAppReadsTheVariablesOfTheCallback() async {
        var events = PaywallFlow.events()
        var read: [(String, String?, Int?)] = []
        events.onCustomCallback = { request in
            read.append((request.name, request.variables["coupon"] as? String, request.variables["tries"] as? Int))
            return PlacementCallbackReply(.failure, data: ["reason": "expired"])
        }
        let (show, result) = begin(PaywallFlow.request(), events)
        await show.render()

        show.web("custom-callback", callback)
        await eventually { !show.received("callbackResult").isEmpty }

        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read.first?.0, "validate_coupon")
        XCTAssertEqual(read.first?.1, "X")
        XCTAssertEqual(read.first?.2, 2)
        show.session.finish(.programmatic)
        _ = await result.value
    }

    func testAnAnswerForAReloadedPageIsDropped() async {
        var events = PaywallFlow.events()
        events.onCustomCallback = { _ in
            await PaywallFlow.settle(100)
            return PlacementCallbackReply(.success)
        }
        let (show, result) = begin(PaywallFlow.request(), events)
        await show.render()

        show.web("custom-callback", callback)
        await PaywallFlow.settle(20)
        show.session.crashed()
        await PaywallFlow.settle(200)

        XCTAssertTrue(show.received("callbackResult").isEmpty)
        show.session.finish(.programmatic)
        _ = await result.value
    }

    func testTheFormResponseBecomesAnEvent() async {
        let (show, result) = begin(PaywallFlow.request(), PaywallFlow.events())
        await show.render()

        show.web("form-response", [
            "formId": .string("f"), "answers": .object(["areas": .array([.string("legs")]), "rating": .number(4)]),
        ])

        let event = presenter.tracked.first { $0.name == "$paywall_form_response" }
        XCTAssertEqual(event?.properties["form_id"], AnyCodable("f"))
        XCTAssertEqual(event?.properties["paywall_id"], AnyCodable("pw1"))
        XCTAssertEqual(
            JSONValue(any: event?.properties["answers"]?.value),
            .object(["areas": .array([.string("legs")]), "rating": .number(4)])
        )
        show.session.finish(.programmatic)
        _ = await result.value
    }

    // MARK: - Purchases

    func testTheAppHearsAboutAPurchaseThatStaysOpen() async {
        var events = PaywallFlow.events()
        var purchases = 0
        events.onPurchased = { purchases += 1 }
        let (show, result) = begin(PaywallFlow.request(), events)
        await show.render()

        show.web("purchase", purchase)
        await eventually { self.presenter.store.isAsked }
        presenter.store.answer(.purchased)
        await eventually { purchases == 1 }
        XCTAssertFalse(show.session.left)
        // The approval of the same purchase does not count again.
        presenter.store.approve?("pro.month")
        await PaywallFlow.settle()

        XCTAssertEqual(purchases, 1)
        XCTAssertEqual(show.received("purchaseState").count, 2)
        show.web("close")
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
    }

    func testAnUnverifiedSaleIsAFailureThatMayHaveBeenPaid() async {
        let error = PurchaseErrorFactory.create(PurchaseErrorCode.validationFailed)
        XCTAssertEqual(PaywallPurchaseStatus(PurchaseResult(success: false, error: error)), .unconfirmed)
        var events = surveyEvents()
        var mayHavePaid: [Bool] = []
        events.onFinish = { mayHavePaid.append($0) }
        let (show, result) = begin(PaywallFlow.request(surveys: survey()), events)
        await show.render()

        show.web("purchase", purchase)
        await eventually { self.presenter.store.isAsked }
        presenter.store.answer(.unconfirmed)
        await eventually { show.received("purchaseState").count == 2 }
        XCTAssertEqual(show.received("purchaseState").last?["outcome"], .string("failed"))
        XCTAssertEqual(show.notices, [PaywallNotice.purchaseFailed.text(language: "pt")])
        show.web("close")

        _ = await result.value
        XCTAssertEqual(mayHavePaid, [true])
    }

    /// The sheet handed back what the user already had: a restore, whatever `closeOnSuccess` says.
    func testWhatTheUserAlreadyHadClosesAsARestore() async {
        for closes in [true, false] {
            let presenter = FlowPresenter()
            var events = surveyEvents()
            var purchases = 0
            var problems = 0
            events.onPurchased = { purchases += 1 }
            events.onPurchaseProblem = { _, _ in problems += 1 }
            let show = presenter.begin(PaywallFlow.request(surveys: survey("purchase") + survey("close")), events)
            let result = Task { await show.session.run() }
            await show.render()

            show.web("purchase", ["productId": .string(FlowPresenter.productId), "closeOnSuccess": .bool(closes)])
            await eventually { presenter.store.isAsked }
            presenter.store.answer(.restored)

            let outcome = await result.value
            XCTAssertEqual(outcome, .restored)
            XCTAssertNil(show.session.survey)
            // A restore that works tells the page nothing either: the paywall leaves.
            XCTAssertEqual(show.received("purchaseState"), [.object(["isPurchasing": .bool(true)])])
            XCTAssertEqual(show.notices, [])
            XCTAssertEqual(presenter.tracked.map { $0.name }, ["paywall", "paywall"])
            XCTAssertEqual(presenter.tracked.last?.properties["reason"], AnyCodable("restored"))
            XCTAssertEqual(purchases, 0)
            XCTAssertEqual(problems, 0)
        }
    }

    /// Asked to close while the sheet was open: the answer of the store wins, as in a purchase.
    func testARestoreFromTheSheetBeatsTheCloseThatWaitedForIt() async {
        let (show, result) = begin(PaywallFlow.request(), PaywallFlow.events())
        await show.render()
        show.web("purchase", purchase)
        await eventually { self.presenter.store.isAsked }

        show.web("close")
        presenter.store.answer(.restored)

        let outcome = await result.value
        XCTAssertEqual(outcome, .restored)
    }

    /// On the first paywall and on the exit offer: access, no other offer.
    func testWhatTheUserAlreadyHadGivesAccessOnTheOfferToo() async throws {
        for onOffer in [false, true] {
            let presenter = FlowPresenter()
            PaywallFlow.serve(config: PaywallFlow.config([("home", "pw1"), ("paywall_decline", "pw2")]))
            let engine = PaywallFlow.engine(presenter)
            var dismissals: [PlacementDismissResult] = []
            var features = 0
            let finished = engine.register(PlacementCall(
                placement: "home", handler: PlacementHandler(onDismiss: { dismissals.append($0) }),
                feature: { features += 1 }
            ))
            await eventually { presenter.shows.count == 1 }
            if onOffer {
                let first = try XCTUnwrap(presenter.shows.first)
                await first.render()
                first.web("close")
                await eventually { presenter.shows.count == 2 }
            }
            let show = try XCTUnwrap(presenter.shows.last)
            await show.render()

            show.web("purchase", purchase)
            await eventually { presenter.store.isAsked }
            presenter.store.answer(.restored)
            await finished.value

            XCTAssertEqual(dismissals, [.restored])
            XCTAssertEqual(features, 1)
            XCTAssertEqual(presenter.shows.count, onOffer ? 2 : 1)
            engine.stop()
        }
    }

    // MARK: - Links and permission

    func testAPlainLinkOpensOutsideExceptInThePreview() async throws {
        let link = try XCTUnwrap(URL(string: "https://site.test/terms"))
        for isPreview in [false, true] {
            let presenter = FlowPresenter()
            var request = PaywallFlow.request()
            request.isPreview = isPreview
            let show = presenter.begin(request, PaywallFlow.events())
            let result = Task { await show.session.run() }
            await show.render()

            show.session.openLink(link)

            XCTAssertEqual(presenter.opened, isPreview ? [] : [link.absoluteString])
            XCTAssertEqual(show.notices, isPreview ? [PaywallNotice.previewAction.text(language: "pt")] : [])
            show.session.finish(.programmatic)
            _ = await result.value
        }
    }

    func testThePermissionStatusIsTheOneOfTheSystem() async {
        let expected: [(UNAuthorizationStatus, String)] = [
            (.authorized, "granted"), (.denied, "denied"), (.provisional, "provisional"),
            (.notDetermined, "notDetermined"),
        ]
        for (status, name) in expected {
            let got = await PaywallPermission.status("notification") { PermissionManager.map(status) }
            XCTAssertEqual(got, name)
        }
        let other = await PaywallPermission.status("camera") {
            XCTFail("nothing to ask the system")
            return .granted
        }
        XCTAssertEqual(other, "unsupported")
        let notReady = await PaywallPermission.status("notification") { nil }
        XCTAssertEqual(notReady, "unsupported")
    }

    // MARK: - Surveys

    func testTheSurveyOnlyHoldsTheExitAndKeepsEveryOption() async {
        let (show, result) = begin(PaywallFlow.request(surveys: survey()), surveyEvents())
        await show.render()

        show.web("close")

        XCTAssertEqual(presenter.tracked.map { $0.name }, ["paywall", "paywall", "$paywall_decline"])
        XCTAssertFalse(show.isGone)
        XCTAssertTrue(show.session.isBusy, "nothing may cover the survey")
        let options = show.session.survey?.options.map(\.id) ?? []
        XCTAssertEqual(Set(options), Set((1...20).map { "o\($0)" }))
        XCTAssertEqual(options.count, 20)
        show.session.dismissSurvey()
        let outcome = await result.value
        XCTAssertEqual(outcome, .declined)
        XCTAssertFalse(presenter.tracked.contains { $0.name == "$survey_response" })
    }

    func testResetTakesTheSurveyAwayEvenWithoutACloseButton() async {
        let (show, result) = begin(PaywallFlow.request(surveys: survey(showClose: false)), surveyEvents())
        await show.render()
        show.web("close")
        show.session.dismissSurvey()
        XCTAssertNotNil(show.session.survey)

        show.session.dropSurvey()

        let outcome = await result.value
        XCTAssertEqual(outcome, .declined)
    }

    func testAnAnswerAfterTheUserChangedIsNotSent() async {
        var events = surveyEvents()
        events.surveyOwnerChanged = { true }
        let (show, result) = begin(PaywallFlow.request(surveys: survey()), events)
        await show.render()
        show.web("close")

        show.session.answerSurvey("o1")

        _ = await result.value
        XCTAssertFalse(presenter.tracked.contains { $0.name == "$survey_response" })
    }

    func testAPurchaseSurveyDoesNotShowTheOneOfWhoGaveUp() async {
        let (show, result) = begin(PaywallFlow.request(surveys: survey("purchase")), surveyEvents())
        await show.render()

        show.web("close")

        XCTAssertNil(show.session.survey)
        _ = await result.value
    }
}
