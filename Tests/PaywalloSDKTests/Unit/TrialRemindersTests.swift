import XCTest
@testable import PaywalloSDK

final class TrialRemindersTests: XCTestCase {
    private final class System {
        var status = PushPermissionStatus.granted
        var answer = PushPermissionStatus.granted
        var asked = 0
        var added: [TrialReminders.Notice] = []
        var removed: [String] = []
    }

    private let system = System()
    private let storage = MemoryStorage.make()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private let reminder = TrialReminder(hoursBefore: 24, title: "T", body: "B")

    private func make() -> TrialReminders {
        let system = system
        return TrialReminders(center: .init(
            status: { system.status },
            requestPermission: {
                system.asked += 1
                return system.answer
            },
            add: { notice in
                system.added.append(notice)
                return true
            },
            remove: { system.removed += $0 }
        ), storage: storage, now: { self.time })
    }

    private func trial(_ id: String = "1", hours: Double = 72, isSandbox: Bool = false) -> StartedTrial {
        StartedTrial(id: id, endsAt: time.addingTimeInterval(hours * 3600), isSandbox: isSandbox)
    }

    private func schedule(_ reminders: TrialReminders, _ trial: StartedTrial) async {
        await reminders.schedule(reminder, trial, userId: "u", stillWanted: { true })
    }

    func testItComesBeforeTheEndOrNotAtAll() async {
        let reminders = make()
        await schedule(reminders, trial(hours: 24))
        XCTAssertTrue(system.added.isEmpty)
        XCTAssertFalse(reminders.isPending)

        await schedule(reminders, trial(hours: 72))
        XCTAssertEqual(system.added, [
            .init(id: "paywallo.trial_reminder.1", title: "T", body: "B", seconds: 48 * 3600),
        ])
        XCTAssertTrue(reminders.isPending)
        time.addTimeInterval(48 * 3600)
        XCTAssertFalse(reminders.isPending)
    }

    func testSandboxComesInAMinute() async {
        await schedule(make(), trial(hours: 0.05, isSandbox: true))
        XCTAssertEqual(system.added.map(\.seconds), [60])
    }

    func testThePermissionIsAskedOnlyIfNeverAsked() async {
        system.status = .denied
        await schedule(make(), trial())
        XCTAssertEqual(system.asked, 0)

        system.status = .notDetermined
        system.answer = .denied
        await schedule(make(), trial())
        XCTAssertEqual(system.asked, 1)
        XCTAssertTrue(system.added.isEmpty)

        system.status = .notDetermined
        await schedule(make(), trial(hours: 1))
        XCTAssertEqual(system.asked, 1, "nothing to schedule, nothing to ask")
    }

    func testWhoLeftDuringTheQuestionGetsNone() async {
        await make().schedule(reminder, trial(), userId: "u", stillWanted: { false })
        XCTAssertTrue(system.added.isEmpty)
    }

    func testTheSameSubscriptionKeepsOneIdentifier() async {
        let reminders = make()
        await schedule(reminders, trial())
        await schedule(reminders, trial())
        await schedule(reminders, trial("2"))
        reminders.setUser("other")
        XCTAssertEqual(system.removed, ["paywallo.trial_reminder.1", "paywallo.trial_reminder.2"])
    }

    func testItIsCancelledWhenTheTrialEnds() async {
        func removed(after states: [String?]) async -> Bool {
            system.removed = []
            await schedule(make(), trial())
            // Another launch: the record is on disk.
            let next = make()
            next.setUser("u")
            states.forEach { next.note(state: $0) }
            let cancelled = !system.removed.isEmpty
            next.setUser(nil)
            return cancelled
        }
        let cases: [(states: [String?], cancelled: Bool)] = [
            (["trial"], false),
            (["trial_cancelled"], true),
            (["trial", "active"], true),
            (["trial", "expired"], true),
            (["trial", nil], false),
            // The server does not know of the purchase yet.
            (["none"], false),
            (["none", "trial"], false),
        ]
        for item in cases {
            let cancelled = await removed(after: item.states)
            XCTAssertEqual(cancelled, item.cancelled, "\(item.states)")
        }
    }

    // MARK: - Message of the page

    private func parsed(_ payload: String) -> TrialReminder? {
        let raw = #"{"type":"purchase","payload":{"productId":"p","trialReminder":\#(payload)}}"#
        guard case .purchase(_, _, let reminder)? = BridgeMessageV2.parse(raw)?.body else { return nil }
        return reminder
    }

    func testTheTextIsPlainAndShort() {
        XCTAssertEqual(
            parsed(#"{"hoursBefore":48,"title":" Seu teste\nacaba ","body":"50% \u0007off 👨‍👩‍👧"}"#),
            TrialReminder(hoursBefore: 48, title: "Seu teste acaba", body: "50%  off 👨‍👩‍👧")
        )
        let long = String(repeating: "a", count: 1000)
        let cut = parsed(#"{"title":"\#(long)","body":"\#(long)"}"#)
        XCTAssertEqual(cut?.title.count, 100)
        XCTAssertEqual(cut?.body.count, 300)
        XCTAssertEqual(cut?.hoursBefore, 24)
    }

    func testAnOddReminderNeverStopsThePurchase() {
        for payload in ["null", "7", "{}", #"{"title":"  ","body":5}"#] {
            XCTAssertNil(parsed(payload), payload)
            let raw = #"{"type":"purchase","payload":{"productId":"p","trialReminder":\#(payload)}}"#
            XCTAssertEqual(BridgeMessageV2.parse(raw)?.body, .purchase(productId: "p", closeOnSuccess: true), payload)
        }
        for hours in ["0", "169", #""12""#] {
            XCTAssertEqual(parsed(#"{"hoursBefore":\#(hours),"title":"t"}"#)?.hoursBefore, 24, hours)
        }
    }
}
