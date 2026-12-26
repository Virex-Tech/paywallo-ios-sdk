import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Ad format of an impression. A value this version does not know goes out as written.
public struct AdFormat: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public static let banner: AdFormat = "banner"
    public static let interstitial: AdFormat = "interstitial"
    public static let rewarded: AdFormat = "rewarded"
    public static let rewardedInterstitial: AdFormat = "rewarded_interstitial"
    public static let native: AdFormat = "native"
    public static let appOpen: AdFormat = "app_open"
    public static let other: AdFormat = "other"
}

/// The sum of the impressions of one currency + network + format: one `ad_revenue` event.
struct AdRevenueTotal: Equatable, Sendable {
    var valueMicros: Int
    let currency: String
    let network: String
    let format: String
    var impressions: Int

    var properties: [String: AnyCodable] {
        [
            "value_micros": AnyCodable(valueMicros),
            "currency": AnyCodable(currency),
            "network": AnyCodable(network),
            "format": AnyCodable(format),
            "impressions": AnyCodable(impressions),
        ]
    }
}

struct AppStateNotifications {
    let leaving: [Notification.Name]
    let returning: Notification.Name

    static var system: AppStateNotifications? {
        #if canImport(UIKit)
        return AppStateNotifications(
            leaving: [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification],
            returning: UIApplication.didBecomeActiveNotification
        )
        #else
        return nil
        #endif
    }
}

/// Sums paid ad impressions for `windowMs` and hands one total per combination to `send`.
/// Same arithmetic as the React Native `AdRevenueAggregator`.
final class AdRevenueAggregator: @unchecked Sendable {
    /// The server refuses an event whose `value_micros` is above this.
    static let maxMicrosPerEvent = 100_000_000
    /// A single impression above this is a unit mistake; splitting it would fill the queue.
    static let maxMicrosPerImpression = 500 * maxMicrosPerEvent

    /// False while the SDK cannot store an event yet: the sum waits instead of being lost.
    var canSend: () -> Bool = { true }
    var send: (AdRevenueTotal) async -> Void = { _ in }
    var debug = false

    private let lock = NSLock()
    private var totals: [AdRevenueTotal] = []
    private var window: Task<Void, Never>?
    /// The last delivery started. Each one waits for the one before, so waiting for this one
    /// means that everything taken from `totals` so far is stored.
    private var delivery: Task<Void, Never>?
    private var offScreen = false
    private let windowMs: Int
    private let center: NotificationCenter
    private var observations: [NSObjectProtocol] = []

    init(
        windowMs: Int = 60_000,
        center: NotificationCenter = .default,
        appState: AppStateNotifications? = .system
    ) {
        self.windowMs = windowMs
        self.center = center
        guard let appState = appState else { return }
        for name in appState.leaving {
            observations.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.setOffScreen(true)
                // The app may die off screen: the open sum goes to disk now.
                self?.deliverOpenSum()
            })
        }
        observations.append(center.addObserver(forName: appState.returning, object: nil, queue: nil) { [weak self] _ in
            self?.setOffScreen(false)
        })
    }

    deinit {
        observations.forEach { center.removeObserver($0) }
        window?.cancel()
    }

    func add(valueMicros: Int, currency: String, network: String, format: String) {
        let code = currency.uppercased()
        guard (0...Self.maxMicrosPerImpression).contains(valueMicros),
              code.utf8.count == 3,
              code.utf8.allSatisfy({ (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) })
        else {
            if debug { print("[Paywallo:AdRevenue] ignored: valueMicros=\(valueMicros) currency=\"\(currency)\"") }
            return
        }

        lock.lock()
        if let index = totals.firstIndex(where: { $0.currency == code && $0.network == network && $0.format == format }) {
            totals[index].valueMicros += valueMicros
            totals[index].impressions += 1
        } else {
            totals.append(AdRevenueTotal(
                valueMicros: valueMicros, currency: code, network: network, format: format, impressions: 1
            ))
        }
        let sendNow = offScreen
        armWindowLocked()
        lock.unlock()

        if sendNow { deliverOpenSum() }
    }

    /// Returns when every sum taken so far, here or by a window or a notification, is stored.
    func flush() async {
        await deliverOpenSum()?.value
    }

    /// Restarts the window for a sum that waited for the SDK to be ready.
    func resume() {
        lock.lock()
        defer { lock.unlock() }
        if !totals.isEmpty { armWindowLocked() }
    }

    /// Drops the open sum. The task returned ends when nothing taken before is still on its
    /// way to the disk.
    func discard() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        window?.cancel()
        window = nil
        totals = []
        return delivery
    }

    // MARK: - Private

    private func armWindowLocked() {
        guard window == nil else { return }
        let intervalNs = UInt64(windowMs) * 1_000_000
        window = Task { [weak self] in
            try? await Task.sleep(nanoseconds: intervalNs)
            guard !Task.isCancelled else { return }
            self?.deliverOpenSum()
        }
    }

    private func setOffScreen(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        offScreen = value
    }

    /// Takes the open sum here, before returning, and stores it in order. Taking it inside a
    /// task of its own would leave a moment when the sum is in nobody's hands and `flush()`
    /// answers too early.
    @discardableResult
    private func deliverOpenSum() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        window?.cancel()
        window = nil
        guard canSend(), !totals.isEmpty else { return delivery }
        let taken = totals
        totals = []
        let previous = delivery
        delivery = Task {
            await previous?.value
            for total in taken { await self.sendInChunks(total) }
        }
        return delivery
    }

    private func sendInChunks(_ total: AdRevenueTotal) async {
        var left = total.valueMicros
        var event = total
        repeat {
            event.valueMicros = min(left, Self.maxMicrosPerEvent)
            left -= event.valueMicros
            await send(event)
            event.impressions = 1
        } while left > 0
    }
}
