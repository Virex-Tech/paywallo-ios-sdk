import Foundation

/// The single config of the app, with ETag, cached in `NativeStorage`.
@MainActor
final class PlacementConfigClient {
    static let storageKey = "@paywallo:placements_config"
    private static let path = "/sdk/v2/paywall-config"
    private static let refreshInterval: TimeInterval = 5 * 60
    private static let requestTimeout: TimeInterval = 10

    private struct Cached: Codable {
        let appKey: String
        let etag: String?
        let body: Data
    }

    private let api: ApiClient
    private let storage: NativeStorage
    private var etag: String?
    private var inflight: Task<Bool, Never>?
    private var lastAttempt = Date.distantPast
    private(set) var document: PlacementConfigDocument?

    init(api: ApiClient, storage: NativeStorage) {
        self.api = api
        self.storage = storage
    }

    func load() {
        guard let data = storage.get(Self.storageKey)?.data(using: .utf8),
              let cached = try? JSONDecoder().decode(Cached.self, from: data),
              cached.appKey == api.appKey,
              let config = PlacementConfigDocument.decode(cached.body) else { return }
        document = config
        etag = cached.etag
    }

    /// With a cache it never waits for the network; without one it awaits the request in
    /// flight (or makes one).
    func current() async -> PlacementConfigDocument? {
        if document == nil { _ = await refresh() }
        return document
    }

    /// `true` when a new config arrived.
    func refreshIfStale() async -> Bool {
        guard Date().timeIntervalSince(lastAttempt) >= Self.refreshInterval else { return false }
        return await refresh()
    }

    @discardableResult
    func refresh() async -> Bool {
        if let inflight { return await inflight.value }
        lastAttempt = Date()
        let task = Task { await self.fetch() }
        inflight = task
        let updated = await task.value
        inflight = nil
        return updated
    }

    private func fetch() async -> Bool {
        // skipRetry: init promises at most one config request.
        let options = RequestOptions(
            headers: etag.map { ["If-None-Match": $0] },
            skipRetry: true,
            timeout: Self.requestTimeout
        )
        guard let response = try? await api.httpClient.getRaw(path: Self.path, options: options) else { return false }
        // `HttpClient` lowercases the header names.
        if response.ok || response.status == 304, let country = response.headers["x-paywallo-country"],
           country.range(of: "^[A-Za-z]{2}$", options: .regularExpression) != nil {
            storage.set(PaywalloConstants.ipCountryKey, value: country.uppercased())
        }
        guard response.ok,
              let config = PlacementConfigDocument.decode(response.data) else { return false }
        document = config
        etag = response.headers["etag"]
        let cached = Cached(appKey: api.appKey, etag: etag, body: response.data)
        if let data = try? JSONEncoder().encode(cached), let json = String(data: data, encoding: .utf8) {
            storage.set(Self.storageKey, value: json)
        }
        return true
    }
}
