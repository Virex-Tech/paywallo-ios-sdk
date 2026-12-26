import Foundation
#if canImport(StoreKit)
import StoreKit
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

/// Notice of the end of the free trial, already in the user's language. Text only.
struct TrialReminder: Equatable {
    let hoursBefore: Double
    let title: String
    let body: String
}

extension TrialReminder {
    /// `trialReminder` of the purchase message; `nil` without a text to show.
    init?(_ value: JSONValue?) {
        let title = Self.clean(value?["title"], maxLength: 100)
        let body = Self.clean(value?["body"], maxLength: 300)
        if title.isEmpty, body.isEmpty { return nil }
        let hours = value?["hoursBefore"]?.numberValue ?? 24
        self.init(hoursBefore: hours >= 1 && hours <= 168 ? hours : 24, title: title, body: body)
    }

    private static func clean(_ value: JSONValue?, maxLength: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in (value?.stringValue ?? "").unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        let text = String(scalars).trimmingCharacters(in: .whitespaces)
        return String(text.prefix(maxLength))
    }
}

struct StartedTrial: Equatable {
    /// One per subscription: buying it again keeps a single notice.
    let id: String
    let endsAt: Date
    /// Sandbox and test mode: the notice comes one minute after the purchase.
    let isSandbox: Bool
}

/// Local notices of the end of a free trial. It never touches the delegate of the notification
/// center, which belongs to the app.
final class TrialReminders: @unchecked Sendable {
    static let prefix = "paywallo.trial_reminder."
    private static let sandboxDelay: TimeInterval = 60

    struct Notice: Equatable {
        let id: String
        let title: String
        let body: String
        let seconds: TimeInterval
    }

    /// The system's side of it.
    struct Center {
        var status: () async -> PushPermissionStatus
        var requestPermission: () async -> PushPermissionStatus
        var add: (Notice) async -> Bool
        var remove: ([String]) -> Void
    }

    private struct Record: Codable {
        let userId: String
        var ids: [String]
        var fireAt: Date
        /// The server already said `trial`: from then on, any other state ends it.
        var seenTrial: Bool
    }

    private let center: Center
    private let storage: NativeStorage
    private let now: () -> Date
    /// Around every read and write of the record.
    private let lock = NSLock()

    init(center: Center = .system, storage: NativeStorage = .shared, now: @escaping () -> Date = { Date() }) {
        self.center = center
        self.storage = storage
        self.now = now
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// After the paywall left the screen: this is where the permission may be asked, once.
    func schedule(
        _ reminder: TrialReminder, _ trial: StartedTrial, userId: String, stillWanted: () -> Bool
    ) async {
        let fireAt = trial.isSandbox
            ? now().addingTimeInterval(Self.sandboxDelay)
            : trial.endsAt.addingTimeInterval(-reminder.hoursBefore * 60 * 60)
        guard fireAt > now() else { return }
        var status = await center.status()
        if status == .notDetermined { status = await center.requestPermission() }
        // The question may have stayed open for long.
        let seconds = fireAt.timeIntervalSince(now())
        guard status == .granted || status == .provisional, seconds > 0, stillWanted() else { return }

        let id = Self.prefix + trial.id
        locked {
            let known = read().flatMap { $0.userId == userId ? $0 : nil }
            let others = (known?.ids ?? []).filter { $0 != id }
            write(Record(
                userId: userId, ids: others + [id], fireAt: max(fireAt, known?.fireAt ?? fireAt), seenTrial: false
            ))
        }
        let notice = Notice(id: id, title: reminder.title, body: reminder.body, seconds: seconds)
        let added = await center.add(notice)
        // The user left while it was being added, after the others were removed.
        if added, !stillWanted() { center.remove([id]) }
    }

    /// Some notice is still to come: the state is worth asking again.
    var isPending: Bool {
        locked {
            guard let record = read() else { return false }
            return record.fireAt > now()
        }
    }

    func setUser(_ userId: String?) {
        locked {
            if let record = read(), record.userId != userId { cancel(record) }
        }
    }

    /// `subscriptionState` of an answer of the server; absent says nothing.
    func note(state: String?) {
        locked {
            guard let state, var record = read() else { return }
            if state == "trial" {
                guard !record.seenTrial else { return }
                record.seenTrial = true
                write(record)
            } else if state == "trial_cancelled" || record.seenTrial {
                cancel(record)
            }
        }
    }

    // MARK: - Under the lock

    private func cancel(_ record: Record) {
        center.remove(record.ids)
        storage.remove(PaywalloConstants.trialReminderKey)
    }

    private func read() -> Record? {
        storage.get(PaywalloConstants.trialReminderKey)
            .flatMap { try? JSONDecoder().decode(Record.self, from: Data($0.utf8)) }
    }

    private func write(_ record: Record) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        storage.set(PaywalloConstants.trialReminderKey, value: String(decoding: data, as: UTF8.self))
    }
}

extension TrialReminders.Center {
    static var system: TrialReminders.Center {
        let permission = PermissionManager()
        return TrialReminders.Center(
            status: { await permission.getStatus() },
            requestPermission: { await permission.requestPermission() },
            add: { await addToSystem($0) },
            remove: { removeFromSystem($0) }
        )
    }

    /// The notification center crashes without an app around it (command line, XCTest).
    private static var isInApp: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    private static func addToSystem(_ notice: TrialReminders.Notice) async -> Bool {
        #if canImport(UserNotifications)
        guard isInApp else { return false }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        // The system reads `body` as a format and strips a lone `%`.
        content.body = notice.body.replacingOccurrences(of: "%", with: "%%")
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: notice.seconds, repeats: false)
        let request = UNNotificationRequest(identifier: notice.id, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    private static func removeFromSystem(_ ids: [String]) {
        #if canImport(UserNotifications)
        guard isInApp else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        #endif
    }
}

#if canImport(StoreKit)
extension IAPService {
    /// The free trial the user just started; `nil` when the purchase was not one.
    func startedTrial(_ productId: String) async -> StartedTrial? {
        guard #available(iOS 15.0, macOS 12.0, *) else { return nil }
        guard let latest = await StoreKit.Transaction.latest(for: productId),
              case .verified(let transaction) = latest,
              let endsAt = transaction.expirationDate else { return nil }
        let product = await catalogProduct(productId)
        guard SaleFacts(transaction: transaction, storeProduct: product, cached: nil).isFreeTrial else { return nil }
        var isSandbox = false
        if #available(iOS 16.0, macOS 13.0, *) { isSandbox = transaction.environment != .production }
        return StartedTrial(id: String(transaction.originalID), endsAt: endsAt, isSandbox: isSandbox)
    }
}
#endif
