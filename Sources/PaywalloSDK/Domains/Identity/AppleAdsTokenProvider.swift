import Foundation
#if canImport(AdServices)
import AdServices
#endif

/// Apple Ads (Search Ads) attribution token. No ATT prompt is needed. The token is valid
/// 24h, so one value is cached per process and reused by `$app_installed` and the
/// deferred-match POST. Never throws: any failure (simulator, iOS < 14.3, no ad click)
/// resolves to nil and the caller just omits the field.
enum AppleAdsTokenProvider {
    private static let lock = NSLock()
    private static var cached: (token: String, at: Date)?

    static func token() async -> String? {
        if let hit = cachedToken() { return hit }
        // Off the caller's executor: attributionToken() is synchronous and can be slow.
        let fresh: String? = await Task.detached(priority: .utility) { fetch() }.value
        if let fresh = fresh { store(fresh) }
        return fresh
    }

    // Sync helper: NSLock is unavailable from async contexts in Swift 6.
    private static func store(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        cached = (token, Date())
    }

    /// `token()` capped at `seconds`: on timeout returns nil right away, while the fetch
    /// keeps running and still fills the cache for the deferred-match retry.
    static func token(timeout seconds: Double, _ op: @escaping @Sendable () async -> String? = { await token() }) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let once = OnceResume(cont)
            Task { once.resume(await op()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                once.resume(nil)
            }
        }
    }

    private final class OnceResume: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<String?, Never>?
        init(_ cont: CheckedContinuation<String?, Never>) { self.cont = cont }
        func resume(_ value: String?) {
            lock.lock()
            let c = cont
            cont = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }

    private static func cachedToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let c = cached, Date().timeIntervalSince(c.at) < 23 * 3600 else { return nil }
        return c.token
    }

    private static func fetch() -> String? {
        #if canImport(AdServices) && os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 14.3, *) {
            do {
                let token = try AAAttribution.attributionToken()
                return token.isEmpty ? nil : token
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}
