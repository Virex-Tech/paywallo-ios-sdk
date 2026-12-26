import XCTest
@testable import PaywalloSDK

private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

final class TestModeStateTests: XCTestCase {
    private let storage = MemoryStorage.make()
    private let clock = Clock()

    private func launch(_ user: String? = "tester") async -> TestMode {
        let mode = TestMode(storage: storage, now: { [clock] in clock.now })
        await mode.load()
        mode.setUser(user)
        return mode
    }

    private func bought(hours: Double = 24) async -> TestMode {
        let mode = await launch()
        mode.answer(until: clock.now.addingTimeInterval(hours * 3600), userId: "tester")
        XCTAssertTrue(mode.record("pro.month", isTrial: true, buyer: "tester"))
        return mode
    }

    func testOnlyTheServerTurnsItOn() async {
        let mode = await launch()
        XCTAssertFalse(mode.isActive)
        XCTAssertFalse(mode.record("pro.month", isTrial: false, buyer: "tester"))
        mode.answer(until: clock.now.addingTimeInterval(-1), userId: "tester")
        XCTAssertFalse(mode.isActive)
        mode.answer(until: clock.now.addingTimeInterval(60), userId: "somebody else")
        XCTAssertFalse(mode.isActive)
        mode.answer(until: clock.now.addingTimeInterval(60), userId: "tester")
        XCTAssertTrue(mode.isActive)
    }

    func testTheLastAnswerHoldsAcrossLaunchesUntilItsEnd() async {
        await bought().saved()
        let next = await launch()
        XCTAssertTrue(next.isActive)
        XCTAssertTrue(next.purchases.isEmpty, "the simulated access is gone: the paywall opens again")
        XCTAssertNil(next.subscription)
        XCTAssertTrue(next.record("pro.month", isTrial: true, buyer: "tester"))
        XCTAssertEqual(next.subscription?.productId, "pro.month")

        clock.now.addTimeInterval(24 * 3600)
        XCTAssertFalse(next.isActive)
        XCTAssertNil(next.subscription)
        await next.saved()
        let left = await storage.secureGet(PaywalloConstants.testModeKey)
        XCTAssertNil(left)
    }

    func testAnotherAnswerKeepsThePurchasesAndLosingTheTesterDropsThem() async {
        let mode = await bought()
        mode.answer(until: clock.now.addingTimeInterval(48 * 3600), userId: "tester")
        XCTAssertEqual(mode.purchases.count, 1)

        mode.answer(until: nil, userId: "tester")
        XCTAssertFalse(mode.isActive)
        mode.answer(until: clock.now.addingTimeInterval(3600), userId: "tester")
        XCTAssertTrue(mode.purchases.isEmpty)
    }

    func testAnotherUserNeverGetsIt() async {
        let mode = await bought()
        await mode.saved()
        let other = await launch("other")
        XCTAssertFalse(other.isActive)

        mode.setUser(nil)
        XCTAssertFalse(mode.isActive)
        mode.setUser("tester")
        XCTAssertFalse(mode.isActive, "it does not come back with the user")
    }

    func testAPurchaseOfWhoAlreadyLeftIsNotRecorded() async {
        let mode = await bought()
        XCTAssertFalse(mode.record("pro.year", isTrial: false, buyer: "earlier"))
        XCTAssertEqual(mode.purchases.map(\.productId), ["pro.month"])
    }

    func testASilentServerDoesNotEndItWhileTheClockIsRight() async {
        let mode = await bought(hours: 7 * 24)
        clock.now.addTimeInterval(6 * 24 * 3600)
        XCTAssertTrue(mode.isActive)
        XCTAssertEqual(mode.purchases.count, 1)
    }

    func testAClockSetBackHoldsForADayAfterTheLastAnswer() async {
        let mode = await bought(hours: 72)
        clock.now.addTimeInterval(20 * 3600)
        XCTAssertTrue(mode.isActive)
        clock.now.addTimeInterval(-19 * 3600)
        XCTAssertTrue(mode.isActive, "20 h since the answer")

        clock.now.addTimeInterval(29 * 3600)
        XCTAssertTrue(mode.isActive, "30 h, with the clock right")
        clock.now.addTimeInterval(-4 * 60)
        XCTAssertTrue(mode.isActive, "a small correction")
        clock.now.addTimeInterval(-10 * 60)
        XCTAssertFalse(mode.isActive)
        XCTAssertNil(mode.subscription)

        await mode.saved()
        let next = await launch()
        XCTAssertFalse(next.isActive, "opening the app again does not help")
        clock.now.addTimeInterval(20 * 60)
        XCTAssertTrue(next.isActive, "the clock is right again")
    }

    func testTheEndCountsFromTheLatestTimeSeen() async {
        let mode = await bought(hours: 24)
        clock.now.addTimeInterval(23 * 3600)
        XCTAssertTrue(mode.isActive)
        clock.now.addTimeInterval(-22 * 3600)
        XCTAssertTrue(mode.isActive)
        clock.now.addTimeInterval(23 * 3600)
        XCTAssertFalse(mode.isActive)
    }

    func testTheSimulatedSubscriptionDoesNotRenew() async {
        let mode = await bought()
        XCTAssertEqual(mode.subscription?.autoRenewEnabled, false)
    }

    func testClearingForgetsThePurchasesAndKeepsTheMode() async {
        let mode = await bought()
        mode.clearPurchases()
        XCTAssertTrue(mode.isActive)
        XCTAssertNil(mode.subscription)
    }

    func testTheLabelsExistInTheThreeLanguages() {
        XCTAssertEqual(["pt-BR", "es-MX", "fr"].map { TestModeLabels(language: $0).banner },
                       ["Modo de teste", "Modo de prueba", "Test mode"])
    }
}

/// The paywall of a tester, with the real session: nothing may reach the store nor the server.
@MainActor
final class TestModePaywallTests: XCTestCase {
    private var presenter = FlowPresenter()

    private func becomeTester() {
        presenter.testMode.setUser(presenter.user)
        presenter.testMode.answer(until: Date().addingTimeInterval(3600), userId: presenter.user)
    }

    private func open(
        isTest: Bool = true, type: String = "subscription", user: String = "tester"
    ) async -> (FlowShow, Task<CloseOutcome, Never>) {
        presenter.user = user
        if isTest { becomeTester() }
        let base = PaywallFlow.request()
        var request = PresentRequest(
            paywallId: base.paywallId, versionId: base.versionId, craftData: base.craftData, settings: base.settings,
            productSlots: base.productSlots,
            products: [(id: FlowPresenter.productId, product: ConfigProduct(
                name: "Pro", type: type, appleProductId: "pro.month", googleProductId: nil, entitlements: nil
            ))],
            context: base.context, tracking: base.tracking
        )
        request.isTest = isTest
        let show = presenter.begin(request, PaywallFlow.events())
        let result = Task { await show.session.run() }
        await show.render()
        return (show, result)
    }

    private func buy(_ show: FlowShow, _ extra: [String: JSONValue] = [:]) {
        show.web("purchase", ["productId": .string(FlowPresenter.productId)].merging(extra) { $1 })
    }

    private func assertNothingReal(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(presenter.store.calls, 0, "store", file: file, line: line)
        XCTAssertEqual(presenter.realCalls, [], file: file, line: line)
        XCTAssertFalse(presenter.tracked.isEmpty, file: file, line: line)
        for event in presenter.tracked {
            XCTAssertEqual(event.properties["testMode"]?.value as? Bool, true, event.name, file: file, line: line)
            XCTAssertEqual(event.properties["environment"]?.value as? String, "sandbox", event.name, file: file, line: line)
            XCTAssertNotEqual(event.name, "transaction", file: file, line: line)
        }
    }

    func testASimulatedPurchaseClosesAsPurchasedWithoutTheStore() async {
        let (show, result) = await open()
        show.choices = [.purchase]
        buy(show)
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(show.banners, ["Modo de teste"])
        XCTAssertEqual(show.asked, [false])
        XCTAssertEqual(presenter.testMode.purchases, [.init(productId: "pro.month", isTrial: false)])
        assertNothingReal()
    }

    func testTheTrialIsOfferedOnlyWhenTheProductHasOne() async {
        presenter.trialPeriod = "P7D"
        let (show, result) = await open()
        show.choices = [.trial]
        buy(show, ["closeOnSuccess": .bool(false)])
        await eventually { !self.presenter.testMode.purchases.isEmpty }
        XCTAssertEqual(show.asked, [true])
        XCTAssertEqual(presenter.testMode.purchases, [.init(productId: "pro.month", isTrial: true)])
        show.session.finish(.declined)
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        assertNothingReal()
    }

    func testCancelErrorAndClearFollowTheRealFlow() async {
        let (show, result) = await open()
        buy(show)
        await eventually { show.received("purchaseState").last?["outcome"] == .string("cancelled") }
        show.choices = [.fail]
        buy(show)
        await eventually { show.received("purchaseState").last?["outcome"] == .string("failed") }
        XCTAssertEqual(show.notices.count, 1)

        XCTAssertTrue(presenter.testMode.record("pro.month", isTrial: false, buyer: "tester"))
        show.choices = [.clear, .cancel]
        buy(show)
        await eventually { show.asked.count == 4 }
        XCTAssertTrue(presenter.testMode.purchases.isEmpty)
        await PaywallFlow.settle()

        show.web("close")
        let outcome = await result.value
        XCTAssertEqual(outcome, .declined)
        assertNothingReal()
    }

    func testRestoreFindsOnlySimulatedPurchases() async {
        let (show, result) = await open()
        show.web("restore")
        await eventually { show.notices.count == 1 }
        XCTAssertTrue(presenter.testMode.record("pro.month", isTrial: false, buyer: "tester"))
        show.web("restore")
        let outcome = await result.value
        XCTAssertEqual(outcome, .restored)
        assertNothingReal()
    }

    func testAConsumableGivesNoAccess() async {
        let (show, result) = await open(type: "consumable")
        show.choices = [.purchase]
        buy(show)
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertTrue(presenter.testMode.purchases.isEmpty)
        assertNothingReal()
    }

    /// Losing the tester with the paywall open must not turn the tap into a real charge.
    func testThePaywallStaysSimulatedWhenTheModeEnds() async {
        let (show, result) = await open()
        presenter.testMode.answer(until: nil, userId: "tester")
        show.choices = [.purchase]
        buy(show)
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertTrue(presenter.testMode.purchases.isEmpty, "who is no longer a tester keeps no access")
        assertNothingReal()
    }

    private func isMarked(_ event: (name: String, properties: [String: AnyCodable])) -> Bool {
        event.properties["testMode"]?.value as? Bool == true
    }

    /// The server answered with the paywall already open.
    func testWhoBecomesATesterWithThePaywallOpenIsSimulatedFromTheTapOn() async {
        for tap in ["purchase", "restore"] {
            presenter = FlowPresenter()
            let (show, result) = await open(isTest: false)
            XCTAssertTrue(show.banners.isEmpty)
            becomeTester()
            if tap == "purchase" {
                show.choices = [.purchase]
                buy(show)
            } else {
                XCTAssertTrue(presenter.testMode.record("pro.month", isTrial: false, buyer: "tester"))
                show.web("restore")
            }
            let outcome = await result.value
            XCTAssertEqual(outcome, tap == "purchase" ? .purchased : .restored)
            XCTAssertEqual(show.banners, ["Modo de teste"], tap)
            XCTAssertEqual(presenter.store.calls, 0, tap)
            XCTAssertEqual(presenter.realCalls, [], tap)
            XCTAssertEqual(presenter.tracked.map { isMarked($0) }, [false, true], "opened, closed: \(tap)")
        }
    }

    func testThePaywallThatTurnedIntoATestStaysOne() async {
        let (show, result) = await open(isTest: false)
        becomeTester()
        buy(show)
        await eventually { show.received("purchaseState").last?["outcome"] == .string("cancelled") }
        presenter.testMode.answer(until: nil, userId: "tester")
        buy(show)
        await eventually { show.asked.count == 2 }
        await PaywallFlow.settle()
        show.web("close")
        _ = await result.value
        XCTAssertEqual(show.banners.count, 1)
        XCTAssertEqual(presenter.store.calls, 0)
        XCTAssertTrue(presenter.tracked.dropFirst().allSatisfy { isMarked($0) })
    }

    /// Asked for approval before the mode: it is a real purchase, and the paywall takes it.
    func testARealPendingPurchaseIsStillTaken() async {
        let (show, result) = await open(isTest: false, user: "")
        buy(show)
        await eventually { self.presenter.store.isAsked }
        presenter.store.answer(.pending)
        await eventually { show.received("purchaseState").last?["outcome"] == .string("pending") }
        becomeTester()
        buy(show)
        await eventually { show.received("purchaseState").last?["outcome"] == .string("cancelled") }
        presenter.store.approve?("pro.month")
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(presenter.store.calls, 1)
        XCTAssertEqual(presenter.realCalls, ["watch", "received"])
    }

    func testAPaywallThatTurnedIntoATestRefreshesNothing() async throws {
        let mode = presenter.testMode
        presenter.user = "tester"
        PaywallFlow.serve(config: PaywallFlow.config([("home", "pw1")]))
        var refreshes = 0
        let engine = PaywallFlow.engine(presenter, distinctId: { "tester" }, configure: { dependencies in
            dependencies.testMode = mode
            dependencies.purchaseCompleted = { refreshes += 1 }
        })
        let finished = engine.register(PlacementCall(placement: "home"))
        await eventually { self.presenter.shows.count == 1 }
        let show = try XCTUnwrap(presenter.shows.first)
        await show.render()
        becomeTester()
        show.choices = [.purchase]
        buy(show)
        await finished.value
        await PaywallFlow.settle()
        XCTAssertEqual(mode.purchases.count, 1)
        XCTAssertEqual(refreshes, 0)
    }

    /// The control of the tests above: outside the mode the same steps go to the store, unmarked.
    func testOutsideTheModeNothingChanges() async {
        let (show, result) = await open(isTest: false)
        buy(show)
        await eventually { self.presenter.store.isAsked }
        presenter.store.answer(.purchased)
        let outcome = await result.value
        XCTAssertEqual(outcome, .purchased)
        XCTAssertTrue(show.banners.isEmpty)
        XCTAssertTrue(show.asked.isEmpty)
        XCTAssertEqual(presenter.realCalls, ["watch", "received"])
        XCTAssertTrue(presenter.tracked.allSatisfy { $0.properties["testMode"] == nil && $0.properties["environment"] == nil })
    }

    // MARK: - Reminder

    private final class Notices {
        var added: [TrialReminders.Notice] = []
        var isGoneWhenAdded = false
    }

    private func remind(into notices: Notices, _ isGone: @escaping @MainActor () -> Bool) {
        presenter.trialReminders = TrialReminders(center: .init(
            status: { .granted },
            requestPermission: { .granted },
            add: { notice in
                await MainActor.run {
                    notices.isGoneWhenAdded = isGone()
                    notices.added.append(notice)
                }
                return true
            },
            remove: { _ in }
        ), storage: MemoryStorage.make())
    }

    private let reminder: [String: JSONValue] = ["trialReminder": .object(["title": .string("Oi"), "body": .string("Fim")])]

    func testTheReminderIsScheduledAfterThePaywallLeaves() async {
        let notices = Notices()
        remind(into: notices) { [presenter] in presenter.shows.last?.isGone == true }
        presenter.startedTrial = StartedTrial(id: "77", endsAt: Date().addingTimeInterval(72 * 3600), isSandbox: false)
        let (show, result) = await open(isTest: false)
        buy(show, reminder)
        await eventually { self.presenter.store.isAsked }
        presenter.store.answer(.purchased)
        _ = await result.value
        await eventually { !notices.added.isEmpty }
        XCTAssertEqual(notices.added.map(\.id), ["paywallo.trial_reminder.77"])
        XCTAssertEqual(notices.added[0].seconds, 48 * 3600, accuracy: 60)
        XCTAssertTrue(notices.isGoneWhenAdded)
    }

    func testNoReminderWithoutATrialNorWithoutAPurchase() async {
        let notices = Notices()
        remind(into: notices) { true }
        for status in [PaywallPurchaseStatus.purchased, .restored] {
            // A purchase that is no trial, then a trial the user already had.
            presenter.startedTrial = status == .purchased
                ? nil : StartedTrial(id: "1", endsAt: Date().addingTimeInterval(72 * 3600), isSandbox: false)
            let (show, result) = await open(isTest: false)
            buy(show, reminder)
            await eventually { self.presenter.store.isAsked }
            presenter.store.answer(status)
            _ = await result.value
        }
        await PaywallFlow.settle()
        XCTAssertTrue(notices.added.isEmpty)
    }

    func testASimulatedTrialRemindsInAMinute() async {
        let notices = Notices()
        remind(into: notices) { true }
        presenter.trialPeriod = "P7D"
        let (show, result) = await open()
        show.choices = [.trial]
        buy(show, reminder)
        _ = await result.value
        await eventually { !notices.added.isEmpty }
        XCTAssertEqual(notices.added[0].id, "paywallo.trial_reminder.test.pro.month")
        XCTAssertEqual(notices.added[0].seconds, 60, accuracy: 5)
        assertNothingReal()
    }
}
