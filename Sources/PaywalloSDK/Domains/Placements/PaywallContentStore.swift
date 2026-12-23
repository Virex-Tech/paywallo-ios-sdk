import Foundation

/// craftData of the paywalls, one file per immutable `versionId`, LRU of 20.
struct PaywallContentStore {
    private static let maxEntries = 20
    let directory: URL

    static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("paywallo-paywalls", isDirectory: true)
    }

    // Only a UUID becomes a file name: nothing like "../" coming from the server.
    private func url(_ versionId: String) -> URL? {
        guard UUID(uuidString: versionId) != nil else { return nil }
        return directory.appendingPathComponent(versionId.lowercased())
    }

    func get(_ versionId: String) -> String? {
        guard let url = url(versionId), let value = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return value
    }

    func set(_ versionId: String, _ craftData: String) {
        guard let url = url(versionId) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? craftData.write(to: url, atomically: true, encoding: .utf8)
        evict()
    }

    private func evict() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        else { return }
        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
        }
        for url in files.sorted(by: { date($0) > date($1) }).dropFirst(Self.maxEntries) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// File first, network otherwise. `nil` when neither has it.
    func load(api: ApiClient, versionId: String) async -> String? {
        if let cached = get(versionId) { return cached }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        guard let id = versionId.addingPercentEncoding(withAllowedCharacters: allowed),
              let response = try? await api.httpClient.getRaw(path: "/sdk/v2/paywall-content/\(id)"),
              response.ok,
              let body = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
              let raw = body["craftData"] else { return nil }
        let craftData: String
        if let text = raw as? String {
            craftData = text
        } else {
            guard JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            craftData = text
        }
        if craftData.isEmpty { return nil }
        set(versionId, craftData)
        return craftData
    }
}
