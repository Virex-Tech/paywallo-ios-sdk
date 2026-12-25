import Foundation

/// Preview link of the editor: `<scheme>://paywallo-preview#t=<token>` (PREVIA.md). Whoever
/// reads deep links for something else has to skip it: the token goes nowhere else.
enum PreviewLink {
    private static let pattern = "^[a-z][a-z0-9+.-]*://paywallo-preview(?=[/?#]|$)"

    static func matches(_ url: String) -> Bool {
        url.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `nil` when the fragment has no well formed `t`.
    static func token(_ url: String) -> String? {
        guard let hash = url.firstIndex(of: "#") else { return nil }
        let pairs = url[url.index(after: hash)...].split(separator: "&")
        guard let token = pairs.first(where: { $0.hasPrefix("t=") })?.dropFirst(2) else { return nil }
        let isValid = token.utf8.count == 48 && token.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 45 || byte == 95
        }
        return isValid ? String(token) : nil
    }
}

/// Opens in the app the draft of the editor's QR code. The token lives in memory only.
@MainActor
final class PaywallPreview {
    private static let path = "/sdk/v2/paywall-preview"
    private static let requestTimeout: TimeInterval = 10

    private struct Response: Decodable {
        let data: Document
    }

    private struct Document: Decodable {
        let paywallId: String
        let craftData: String
        let settings: JSONValue
        let productSlots: [ProductSlot]
        let products: [String: ConfigProduct]
    }

    private enum Fetched {
        case document(Document)
        case failure(PaywallNotice)
    }

    /// The link in progress: the same one arriving twice opens only once.
    private var current: String?
    private var stops = 0
    /// Longest a notice waits for the app to have a window.
    var noticeTimeoutMs = 10_000

    nonisolated init() {}

    /// Returns right away; the task ends when the preview left the screen. `notify` answers
    /// `false` while there is no window to show the notice on.
    @discardableResult
    func receive(
        _ url: String,
        engine: PlacementEngine,
        ready: @escaping () async -> Void,
        notify: @escaping @MainActor (PaywallNotice) -> Bool
    ) -> Task<Void, Never> {
        let stops = stops
        guard let token = PreviewLink.token(url), current == nil else {
            let notice: PaywallNotice = PreviewLink.token(url) == nil ? .previewInvalid : .previewBusy
            let isRepeated = current != nil && PreviewLink.token(url) == current
            return Task {
                await ready()
                if !isRepeated, stops == self.stops { await self.show(notice, notify) }
            }
        }
        current = token
        engine.isPreviewActive = true
        return Task {
            let failure = await self.open(token, engine, ready)
            guard stops == self.stops else { return }
            self.current = nil
            engine.isPreviewActive = false
            if let failure { await self.show(failure, notify) }
        }
    }

    /// On a cold start the notice may be ready before the app has a window.
    private func show(_ notice: PaywallNotice, _ notify: @MainActor (PaywallNotice) -> Bool) async {
        let stops = stops
        for _ in 0..<max(1, noticeTimeoutMs / 50) where stops == self.stops {
            if notify(notice) { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// fullReset(): whatever is still loading does not open nor warn.
    func stop() {
        stops += 1
        current = nil
    }

    /// The notice to show, or `nil`.
    private func open(_ token: String, _ engine: PlacementEngine, _ ready: () async -> Void) async -> PaywallNotice? {
        let stops = stops
        let dismissals = engine.dismissals
        await ready()
        guard await engine.waitForStart(), let api = engine.runtime?.dependencies.api else { return .previewUnavailable }
        if engine.isPaywallOpen { return .previewBusy }
        let document: Document
        switch await fetch(token, api) {
        case .document(let value): document = value
        case .failure(let notice): return dismissals == engine.dismissals ? notice : nil
        }
        guard await engine.waitForPresenter() else { return .previewUnavailable }
        let context = await engine.previewContext()
        // `dismissPaywall()` or `fullReset()` while loading: it does not open anymore.
        guard stops == self.stops, dismissals == engine.dismissals else { return nil }
        if engine.isPaywallOpen { return .previewBusy }
        let request = PresentRequest(
            paywallId: document.paywallId,
            versionId: "preview",
            craftData: document.craftData,
            settings: document.settings,
            productSlots: document.productSlots,
            products: document.products.sorted { $0.key < $1.key }.map { (id: $0.key, product: $0.value) },
            context: context,
            tracking: PresentRequest.Tracking(
                placement: "preview", campaignId: "", audienceId: "", epoch: 0, variantId: ""
            ),
            isPreview: true
        )
        return await engine.presentPreview(request) == .loadFailed ? .previewUnavailable : nil
    }

    /// One call, straight to the HTTP client: no retry, queue, cache nor log with the token.
    private func fetch(_ token: String, _ api: ApiClient) async -> Fetched {
        guard let body = try? JSONEncoder().encode(["token": token]) else { return .failure(.previewUnavailable) }
        let options = RequestOptions(body: body, skipRetry: true, timeout: Self.requestTimeout)
        guard let response = try? await api.httpClient.postRaw(path: Self.path, options: options) else {
            return .failure(.previewUnavailable)
        }
        if response.status == 404 { return .failure(.previewInvalid) }
        guard response.ok,
              let document = (try? JSONDecoder().decode(Response.self, from: response.data))?.data,
              document.settings["presentation"]?.objectValue != nil else { return .failure(.previewUnavailable) }
        return .document(document)
    }
}
