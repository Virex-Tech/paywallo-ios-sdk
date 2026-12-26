import Foundation

#if canImport(WebKit)
import WebKit

#if canImport(UIKit)
import UIKit
#endif

// MARK: - PaywalloWebViewDelegate

public protocol PaywalloWebViewDelegate: AnyObject {
    func webView(_ webView: PaywalloWebView, didReceiveMessage message: PaywallMessage)
    func webViewDidFinishLoad(_ webView: PaywalloWebView)
    func webView(_ webView: PaywalloWebView, didFailWithError error: Error)
    func webViewContentProcessDidTerminate(_ webView: PaywalloWebView)
    /// Only with `allowedOrigin`: the message body as sent by the page.
    func webView(_ webView: PaywalloWebView, didReceiveRawMessage body: String)
}

public extension PaywalloWebViewDelegate {
    func webView(_ webView: PaywalloWebView, didReceiveRawMessage body: String) {}
    func webViewContentProcessDidTerminate(_ webView: PaywalloWebView) {}
}

// MARK: - PaywalloWebView

/// WKWebView wrapper for paywall rendering.
/// - Injects the ReactNativeWebView bridge shim on page load.
/// - Handles messages from JS via the "paywallo" message handler.
/// - URL policy: allows https://, about:, mailto:, itms-apps://. Blocks http://, javascript:, data:.
/// - With `allowedOrigin` (paywalls v2): messages only from the main frame of that origin,
///   navigation outside it never happens inside the view.
public final class PaywalloWebView: NSObject {

    // MARK: - Public

    public let webView: WKWebView
    public weak var delegate: PaywalloWebViewDelegate?

    private var allowedOrigin: URL?
    /// With `allowedOrigin`: the user tapped a link to somewhere else.
    var onLink: ((URL) -> Void)?

    // MARK: - Init

    convenience init(allowedOrigin: URL) {
        self.init()
        self.allowedOrigin = allowedOrigin
#if os(iOS)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
#endif
    }

    public override init() {
        let config = WKWebViewConfiguration()

        // Message handler placeholder — added after super.init
        let userContentController = WKUserContentController()
        config.userContentController = userContentController

        // Inject bridge script at document start
        let bridgeScript = WKUserScript(
            source: PaywallScripts.buildPaywallInjectionScript(),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        userContentController.addUserScript(bridgeScript)

        webView = WKWebView(frame: .zero, configuration: config)
#if os(iOS)
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
#endif

        super.init()

        // Add self as message handler (after super.init so weak refs are safe)
        userContentController.add(WeakMessageHandler(delegate: self), name: "paywallo")
        webView.navigationDelegate = self
    }

    // MARK: - Loading

    public func load(url: URL) {
        let request = URLRequest(url: url)
        webView.load(request)
    }

    public func load(htmlString: String, baseURL: URL? = nil) {
        webView.loadHTMLString(htmlString, baseURL: baseURL)
    }

    // MARK: - JS Evaluation

    public func evaluateJavaScript(_ script: String) {
        // The script carries user data: never run it on a page from somewhere else.
        if let allowedOrigin {
            guard let current = webView.url, PaywallURLPolicy.sameOrigin(current, allowedOrigin) else { return }
        }
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    public func sendPurchaseState(isPurchasing: Bool) {
        let script = PaywallScripts.buildPurchaseStateScript(isPurchasing: isPurchasing)
        evaluateJavaScript(script)
    }

    // MARK: - URL Policy

    private func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }

        switch scheme {
        case "https", "about", "mailto", "itms-apps":
            return true
        case "http", "javascript", "data":
            return false
        default:
            return false
        }
    }
}

// MARK: - WKScriptMessageHandler

extension PaywalloWebView: WKScriptMessageHandler {
    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive scriptMessage: WKScriptMessage
    ) {
        guard let body = scriptMessage.body as? String else { return }

        if let allowedOrigin {
            let origin = scriptMessage.frameInfo.securityOrigin
            var components = URLComponents()
            components.scheme = origin.protocol
            components.host = origin.host
            components.port = origin.port == 0 ? nil : origin.port
            guard scriptMessage.frameInfo.isMainFrame, let url = components.url,
                  PaywallURLPolicy.sameOrigin(url, allowedOrigin) else { return }
            // v2 parses the raw body itself.
            delegate?.webView(self, didReceiveRawMessage: body)
            return
        }

        if let message = PaywallMessageParser.parse(body) {
            delegate?.webView(self, didReceiveMessage: message)
        }
    }
}

// MARK: - WKNavigationDelegate

extension PaywalloWebView: WKNavigationDelegate {

    /// `decisionHandler` as WebKit declares it in each Xcode. With any other type the method does
    /// not implement the delegate: it compiles, and the navigation policy is silently ignored.
    #if compiler(>=6.0)
    public typealias PolicyHandler<Policy> = @MainActor @Sendable (Policy) -> Void
    #else
    public typealias PolicyHandler<Policy> = (Policy) -> Void
    #endif

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        delegate?.webViewDidFinishLoad(self)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        report(error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        delegate?.webViewContentProcessDidTerminate(self)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping PolicyHandler<WKNavigationResponsePolicy>
    ) {
        if allowedOrigin != nil, navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
            delegate?.webView(self, didFailWithError: URLError(.badServerResponse))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func report(_ error: Error) {
        // A navigation we cancelled ourselves (policy above) is not a load failure.
        let failure = error as NSError
        if allowedOrigin != nil,
           (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled)
            || (failure.domain == "WebKitErrorDomain" && failure.code == 102) {
            return
        }
        delegate?.webView(self, didFailWithError: error)
    }

    private func decidePaywallNavigation(
        _ action: WKNavigationAction, url: URL, allowedOrigin: URL
    ) -> WKNavigationActionPolicy {
        let scheme = url.scheme?.lowercased() ?? ""
        // Subframes (videos, etc.) cannot talk to the SDK.
        if let frame = action.targetFrame, !frame.isMainFrame {
            return scheme == "https" || scheme == "about" ? .allow : .cancel
        }
        if action.targetFrame != nil, PaywallURLPolicy.sameOrigin(url, allowedOrigin) { return .allow }
        // Outside the origin: never in here, and only if the user tapped.
        if action.navigationType == .linkActivated, ["https", "mailto", "itms-apps"].contains(scheme) {
            onLink?(url)
        }
        return .cancel
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping PolicyHandler<WKNavigationActionPolicy>
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        if let allowedOrigin {
            decisionHandler(decidePaywallNavigation(navigationAction, url: url, allowedOrigin: allowedOrigin))
            return
        }

        // mailto: and App Store links must be opened by the OS — WKWebView
        // cannot load them inline. Cancel the navigation and hand off to UIApplication.
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "mailto" || scheme == "itms-apps" {
#if os(iOS)
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
#endif
            decisionHandler(.cancel)
            return
        }

        if isAllowedURL(url) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}

// MARK: - WeakMessageHandler (avoids WKWebView retain cycle)

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: PaywalloWebView?

    init(delegate: PaywalloWebView) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

#endif // canImport(WebKit)
