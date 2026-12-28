#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit
import StoreKit
import SafariServices

/// Puts the v2 paywalls on screen, one at a time.
@MainActor
final class PlacementPresenter: PlacementPresenting {
    private let webURL: () -> String?
    private let dependencies: PresentationDependencies
    private var current: PlacementViewController?
    private var warm: PaywalloWebView?
    private var warmed = false

    init(webURL: @escaping () -> String?, dependencies: PresentationDependencies) {
        self.webURL = webURL
        self.dependencies = dependencies
    }

    var isAvailable: Bool { Self.topViewController() != nil }
    var isPresenting: Bool { current != nil }
    var isBusy: Bool { current?.session?.isBusy ?? false }
    var isPreviewing: Bool { current?.session?.isPreview ?? false }

    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome {
        guard current == nil, let top = Self.topViewController(), let url = url(for: request.paywallId) else {
            return .loadFailed
        }
        // On a slow network both would download the renderer at once and this one would time out.
        warmed = true
        warm = nil
        let controller = PlacementViewController(url: url, settings: request.settings)
        var dependencies = self.dependencies
        dependencies.openURL = { Self.open($0, inApp: $1) }
        dependencies.haptic = { Self.haptic($0) }
        dependencies.requestReview = { Self.requestReview() }
        // Counted only once the paywall is really on screen.
        let heartbeat = PaywallHeartbeat()
        var events = events
        let onVisible = events.onVisible
        events.onVisible = {
            // Its crash recovery sends a `closed` that would not carry the mark of the test mode.
            if request.isPreview || request.isTest { return onVisible() }
            heartbeat.startHeartbeat(
                paywallId: request.paywallId,
                placement: request.tracking.placement,
                variantId: request.tracking.variantId,
                campaignId: request.tracking.campaignId
            )
            onVisible()
        }
        let onTestMode = events.onTestMode
        events.onTestMode = {
            heartbeat.stopHeartbeat()
            onTestMode()
        }
        // The `closed` event goes out here: an app killed during the survey must not send another.
        let onFinish = events.onFinish
        events.onFinish = { mayHavePaid in
            heartbeat.stopHeartbeat()
            onFinish(mayHavePaid)
        }
        let session = PaywallPresentationSession(
            request: request, events: events, surface: controller, dependencies: dependencies
        )
        controller.session = session
        current = controller

        top.present(controller, animated: false)
        let outcome = await session.run()
        heartbeat.stopHeartbeat()
        current = nil
        return outcome
    }

    /// Downloads the renderer once so the first presentation finds it in the HTTP cache.
    func preload(_ request: PresentRequest) async {
        guard !warmed, let url = url(for: request.paywallId) else { return }
        _ = await dependencies.loadStoreProducts(Array(PaywallProductsBuilder.storeIds(request.products).values))
        guard !warmed else { return }
        warmed = true
        let view = PaywalloWebView(allowedOrigin: url)
        warm = view
        view.load(url: url)
    }

    func dismiss() {
        current?.session?.finish(.programmatic)
    }

    func closePreview() async {
        guard let preview = current, preview.session?.isPreview == true else { return }
        preview.session?.finish(.programmatic)
        for _ in 0..<100 where current === preview {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func dropSurvey() {
        current?.session?.dropSurvey()
    }

    /// Notice with no paywall of ours on screen. `false` while there is no window to show it on.
    static func alert(_ message: String) -> Bool {
        guard let top = topViewController(), top.viewIfLoaded?.window != nil else { return false }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(alert, animated: true)
        return true
    }

    /// The sheet of a test purchase made without a paywall of ours.
    static func askTestPurchase(_ labels: TestModeLabels, hasTrial: Bool) async -> TestPurchaseChoice {
        guard let top = topViewController() else { return .cancel }
        let choice = DeadlineBox<TestPurchaseChoice>()
        let alert = testPurchaseAlert(labels, hasTrial: hasTrial) { choice.value = $0 }
        top.present(alert, animated: true)
        // UIKit may drop it, and the app may take it down: then no button ever answers.
        repeat {
            try? await Task.sleep(nanoseconds: 500_000_000)
        } while choice.value == nil && alert.viewIfLoaded?.window != nil
        // The answer of a button comes when the sheet has just left.
        if choice.value == nil { try? await Task.sleep(nanoseconds: 500_000_000) }
        return choice.value ?? .cancel
    }

    static func testPurchaseAlert(
        _ labels: TestModeLabels, hasTrial: Bool, onChoice: @escaping (TestPurchaseChoice) -> Void
    ) -> UIAlertController {
        let alert = UIAlertController(title: labels.banner, message: labels.message, preferredStyle: .alert)
        func add(_ title: String, _ choice: TestPurchaseChoice, _ style: UIAlertAction.Style = .default) {
            alert.addAction(UIAlertAction(title: title, style: style) { _ in onChoice(choice) })
        }
        add(labels.purchase, .purchase)
        if hasTrial { add(labels.trial, .trial) }
        add(labels.fail, .fail)
        add(labels.clear, .clear, .destructive)
        add(labels.cancel, .cancel, .cancel)
        return alert
    }

    private func url(for paywallId: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        guard let base = webURL(), let id = paywallId.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "\(base)/paywall/\(id)")
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }

    private static func open(_ value: String, inApp: Bool) {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        guard let url = URL(string: value), PaywallURLPolicy.canOpen(url, appSchemes: Set(schemes)) else { return }
        // SFSafariViewController throws an exception for anything but http(s).
        if inApp, url.scheme?.lowercased() == "https", let top = topViewController() {
            top.present(SFSafariViewController(url: url), animated: true)
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private static func haptic(_ style: String) {
        let impacts: [String: UIImpactFeedbackGenerator.FeedbackStyle] = [
            "light": .light, "medium": .medium, "heavy": .heavy, "soft": .soft, "rigid": .rigid,
        ]
        let notifications: [String: UINotificationFeedbackGenerator.FeedbackType] = [
            "success": .success, "warning": .warning, "error": .error,
        ]
        if let impact = impacts[style] {
            UIImpactFeedbackGenerator(style: impact).impactOccurred()
        } else if let notification = notifications[style] {
            UINotificationFeedbackGenerator().notificationOccurred(notification)
        } else {
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private static func requestReview() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else { return }
        if #available(iOS 18.0, *) {
            AppStore.requestReview(in: scene)
        } else {
            SKStoreReviewController.requestReview(in: scene)
        }
    }
}

/// Container of CONTRATO §1 presentation styles. Never closes by itself (background,
/// backdrop tap): only the paywall, the drawer drag or `dismissPaywall()` close it.
final class PlacementViewController: UIViewController, PaywallSurface, PaywalloWebViewDelegate {
    private enum Style: String {
        case fullscreen, push, modal, none, drawer, popup
    }

    private static let animationDuration: TimeInterval = 0.3
    private static let dragToClose: CGFloat = 90

    var session: PaywallPresentationSession?

    private let url: URL
    private let style: Style
    private let presentation: JSONValue?
    private let sheetColor: UIColor
    private let paywall: PaywalloWebView
    private let backdrop = UIView()
    private let sheet = UIView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var isRevealed = false
    private var isShown = false
    private var isLeaving = false
    private var surveyView: PaywallSurveyView?
    private var testBanner: UILabel?
    /// The test sheet is open, waiting for a choice.
    private var testAnswer: ((TestPurchaseChoice) -> Void)?
    private var appearWaiters: [CheckedContinuation<Void, Never>] = []

    init(url: URL, settings: JSONValue) {
        self.url = url
        self.presentation = settings["presentation"]
        self.style = presentation?["style"]?.stringValue.flatMap(Style.init) ?? .modal
        self.sheetColor = Self.color(settings["backgroundColor"]?.stringValue) ?? .white
        self.paywall = PaywalloWebView(allowedOrigin: url)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static func color(_ hex: String?) -> UIColor? {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = Int(hex.dropFirst(), radix: 16) else {
            return nil
        }
        return UIColor(
            red: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }

    private func percent(_ key: String, _ fallback: Double) -> CGFloat {
        let value = presentation?[key]?.numberValue ?? 0
        return CGFloat(value > 0 ? min(100, value) : fallback) / 100
    }

    private var isFull: Bool { style == .fullscreen || style == .push || style == .none }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdrop.backgroundColor = isFull ? .clear : UIColor.black.withAlphaComponent(0.4)
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)

        sheet.backgroundColor = sheetColor
        sheet.clipsToBounds = true
        let defaultRadius: Double = style == .drawer || style == .popup ? 15 : 0
        sheet.layer.cornerRadius = isFull ? 0 : CGFloat(presentation?["cornerRadius"]?.numberValue ?? defaultRadius)
        if style != .popup {
            sheet.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        }
        view.addSubview(sheet)

        paywall.delegate = self
        paywall.onLink = { [weak self] in self?.session?.openLink($0) }
        paywall.webView.isOpaque = false
        paywall.webView.backgroundColor = sheetColor
        paywall.webView.scrollView.backgroundColor = sheetColor
        sheet.addSubview(paywall.webView)

        spinner.startAnimating()
        sheet.addSubview(spinner)

        if style == .drawer {
            sheet.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag)))
        }
        // Hidden until the renderer says it rendered.
        view.alpha = 0
        paywall.load(url: url)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        var width = bounds.width
        var height = bounds.height
        switch style {
        case .modal:
            width *= percent("widthPct", 100)
            height *= percent("heightPct", 100)
        case .drawer:
            height *= percent("heightPct", 70)
        case .popup:
            width *= percent("widthPct", 80)
            height *= percent("heightPct", 70)
        case .fullscreen, .push, .none:
            break
        }
        let y = style == .popup ? (bounds.height - height) / 2 : bounds.height - height
        // Keeps the drag/entrance transform out of the frame math.
        let transform = sheet.transform
        sheet.transform = .identity
        sheet.frame = CGRect(x: (bounds.width - width) / 2, y: y, width: width, height: height)
        sheet.transform = transform
        paywall.webView.frame = sheet.bounds
        spinner.center = CGPoint(x: sheet.bounds.midX, y: sheet.bounds.midY)
        if let testBanner {
            let text = testBanner.intrinsicContentSize
            let size = CGSize(width: min(text.width + 20, sheet.bounds.width), height: text.height + 8)
            testBanner.frame = CGRect(
                x: (sheet.bounds.width - size.width) / 2,
                y: max(0, view.safeAreaInsets.top - y) + 4,
                width: size.width,
                height: size.height
            )
            testBanner.layer.cornerRadius = size.height / 2
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isShown = true
        appearWaiters.forEach { $0.resume() }
        appearWaiters = []
        // Loading stays invisible for a moment; a slow page gets the sheet with a spinner.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.enter() }
    }

    /// Dismissed by the host app, not by us.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !isLeaving, isBeingDismissed || presentingViewController == nil {
            session?.finish(.programmatic)
        }
    }

    private var movement: CGAffineTransform {
        if UIAccessibility.isReduceMotionEnabled { return .identity }
        switch style {
        case .push: return CGAffineTransform(translationX: view.bounds.width, y: 0)
        case .modal, .drawer: return CGAffineTransform(translationX: 0, y: view.bounds.height)
        case .popup: return CGAffineTransform(scaleX: 0.85, y: 0.85)
        case .fullscreen, .none: return .identity
        }
    }

    private func enter() {
        guard !isRevealed, !isLeaving else { return }
        isRevealed = true
        view.layoutIfNeeded()
        sheet.transform = movement
        let animations = {
            self.view.alpha = 1
            self.sheet.transform = .identity
        }
        if style == .none {
            animations()
        } else {
            UIView.animate(withDuration: Self.animationDuration, delay: 0, options: .curveEaseOut, animations: animations)
        }
    }

    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        let offset = max(0, gesture.translation(in: view).y)
        switch gesture.state {
        case .changed:
            sheet.transform = CGAffineTransform(translationX: 0, y: offset)
        case .ended, .cancelled:
            if offset > Self.dragToClose { session?.finish(.declined) }
            // Still here (short drag, purchase running or survey open): back in place.
            if session?.left != true {
                UIView.animate(withDuration: 0.2) { self.sheet.transform = .identity }
            }
        default:
            break
        }
    }

    // MARK: - PaywallSurface

    func inject(_ script: String) {
        paywall.evaluateJavaScript(script)
    }

    func reveal() {
        spinner.stopAnimating()
        enter()
    }

    func reload() {
        spinner.startAnimating()
        paywall.load(url: url)
    }

    func notify(_ message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    func showSurvey(_ survey: Survey, labels: SurveyLabels) {
        view.endEditing(true)
        let overlay = PaywallSurveyView(
            survey: survey,
            labels: labels,
            onAnswer: { [weak self] in self?.session?.answerSurvey($0, customText: $1) },
            onClose: { [weak self] in self?.session?.dismissSurvey() }
        )
        overlay.frame = view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay)
        surveyView = overlay
        UIAccessibility.post(notification: .screenChanged, argument: overlay)
    }

    func showTestBanner(_ text: String) {
        loadViewIfNeeded()
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        label.clipsToBounds = true
        sheet.addSubview(label)
        testBanner = label
        view.setNeedsLayout()
    }

    func askTestPurchase(_ labels: TestModeLabels, hasTrial: Bool) async -> TestPurchaseChoice {
        // UIKit drops an alert presented over another, and nobody would answer it.
        for _ in 0..<20 where presentedViewController?.isBeingDismissed == true {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !isLeaving, testAnswer == nil, presentedViewController == nil else { return .cancel }
        return await withCheckedContinuation { continuation in
            testAnswer = { [weak self] choice in
                self?.testAnswer = nil
                continuation.resume(returning: choice)
            }
            let alert = PlacementPresenter.testPurchaseAlert(labels, hasTrial: hasTrial) { [weak self] choice in
                self?.testAnswer?(choice)
            }
            present(alert, animated: true)
        }
    }

    func dismiss() async {
        isLeaving = true
        testAnswer?(.cancel)
        surveyView?.removeFromSuperview()
        surveyView = nil
        // UIKit ignores a dismiss issued before the presentation finished.
        if !isShown, presentingViewController != nil {
            await withCheckedContinuation { appearWaiters.append($0) }
        }
        if isRevealed, style != .none, presentingViewController != nil {
            await withCheckedContinuation { continuation in
                UIView.animate(withDuration: Self.animationDuration, animations: {
                    self.view.alpha = 0
                    self.sheet.transform = self.movement
                }, completion: { _ in continuation.resume() })
            }
        }
        guard let presenting = presentingViewController else { return }
        await withCheckedContinuation { continuation in
            presenting.dismiss(animated: false) { continuation.resume() }
        }
    }

    // MARK: - PaywalloWebViewDelegate

    func webView(_ webView: PaywalloWebView, didReceiveMessage message: PaywallMessage) {}

    func webView(_ webView: PaywalloWebView, didReceiveRawMessage body: String) {
        session?.handle(body)
    }

    func webViewDidFinishLoad(_ webView: PaywalloWebView) {}

    func webView(_ webView: PaywalloWebView, didFailWithError error: Error) {
        session?.loadError()
    }

    func webViewContentProcessDidTerminate(_ webView: PaywalloWebView) {
        session?.crashed()
    }
}
#endif
