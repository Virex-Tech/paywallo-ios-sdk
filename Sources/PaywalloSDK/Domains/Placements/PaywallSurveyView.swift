#if canImport(UIKit) && canImport(WebKit)
import UIKit

/// The survey over the paywall (CONTRATO §8). A view, not a controller, so the paywall stays
/// the top controller for the store sheet and the dismissal.
final class PaywallSurveyView: UIView, UITextViewDelegate {
    private enum Palette {
        static let card = dynamic(0xffffff, 0x1c1c1e)
        static let text = dynamic(0x111111, 0xf5f5f7)
        static let muted = dynamic(0x5f6368, 0xa1a1a6)
        static let option = dynamic(0xf1f2f4, 0x2c2c2e)
        static let accent = dynamic(0x111111, 0xf5f5f7)
        static let onAccent = dynamic(0xffffff, 0x111111)

        private static func dynamic(_ light: Int, _ dark: Int) -> UIColor {
            UIColor { rgb($0.userInterfaceStyle == .dark ? dark : light) }
        }

        private static func rgb(_ value: Int) -> UIColor {
            UIColor(
                red: CGFloat((value >> 16) & 0xff) / 255,
                green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255,
                alpha: 1
            )
        }
    }

    private static let padding: CGFloat = 20

    private let canClose: Bool
    private let onAnswer: (_ optionId: String, _ customText: String) -> Void
    private let onClose: () -> Void
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let textView = UITextView()
    private let placeholder = UILabel()
    private var otherButton: SurveyButton?
    private var sendButton: SurveyButton?

    init(
        survey: Survey,
        labels: SurveyLabels,
        onAnswer: @escaping (_ optionId: String, _ customText: String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.canClose = survey.showClose
        self.onAnswer = onAnswer
        self.onClose = onClose
        super.init(frame: .zero)
        backgroundColor = UIColor.black.withAlphaComponent(0.5)
        accessibilityViewIsModal = true
        layOut()
        fill(survey, labels)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardShown), name: UIResponder.keyboardDidShowNotification, object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func layOut() {
        let card = UIView()
        card.backgroundColor = Palette.card
        card.layer.cornerRadius = 20
        card.clipsToBounds = true
        stack.axis = .vertical
        stack.spacing = 10
        // From the top of the safe area to the keyboard (or the bottom of the screen).
        let area = UILayoutGuide()
        addLayoutGuide(area)
        addSubview(card)
        card.addSubview(scroll)
        scroll.addSubview(stack)
        for view in [card, scroll, stack] { view.translatesAutoresizingMaskIntoConstraints = false }

        let width = card.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * Self.padding)
        width.priority = .defaultHigh
        let height = scroll.heightAnchor.constraint(equalTo: stack.heightAnchor, constant: 2 * Self.padding)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            area.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            area.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: area.centerYAnchor),
            card.heightAnchor.constraint(lessThanOrEqualTo: area.heightAnchor, constant: -Self.padding),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            width,
            height,
            scroll.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Self.padding),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -Self.padding),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: Self.padding),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -Self.padding),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -2 * Self.padding),
        ])
    }

    private func fill(_ survey: Survey, _ labels: SurveyLabels) {
        if canClose { stack.addArrangedSubview(closeRow(labels.close)) }
        let title = Self.label(survey.title, size: 20, weight: .bold, color: Palette.text)
        title.accessibilityTraits = .header
        stack.addArrangedSubview(title)
        if let message = survey.message {
            stack.addArrangedSubview(Self.label(message, size: 15, weight: .regular, color: Palette.muted))
        }
        for option in survey.options {
            stack.addArrangedSubview(button(option.title) { [weak self] in self?.onAnswer(option.id, "") })
        }
        guard survey.allowOther else { return }
        let other = button(labels.other) { [weak self] in self?.askOther() }
        otherButton = other
        stack.addArrangedSubview(other)

        setUpTextView(labels.placeholder)
        stack.addArrangedSubview(textView)
        let send = SurveyButton(
            title: Self.label(labels.send, size: 16, weight: .semibold, color: Palette.onAccent),
            background: Palette.accent
        ) { [weak self] in
            guard let self else { return }
            self.onAnswer(Survey.other, self.textView.text)
        }
        send.isEnabled = false
        send.isHidden = true
        sendButton = send
        stack.addArrangedSubview(send)
    }

    private func closeRow(_ name: String) -> UIView {
        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.tintColor = Palette.muted
        close.accessibilityLabel = name
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .touchUpInside)
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return UIStackView(arrangedSubviews: [UIView(), close])
    }

    private func setUpTextView(_ hint: String) {
        textView.isHidden = true
        textView.delegate = self
        textView.font = Self.font(16, .regular)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = Palette.text
        textView.backgroundColor = Palette.option
        textView.layer.cornerRadius = 12
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 11, bottom: 12, right: 11)
        textView.accessibilityLabel = hint
        textView.heightAnchor.constraint(equalToConstant: 100).isActive = true

        placeholder.text = hint
        placeholder.font = textView.font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = Palette.muted
        placeholder.isAccessibilityElement = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        textView.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: textView.frameLayoutGuide.topAnchor, constant: 12),
            placeholder.leadingAnchor.constraint(equalTo: textView.frameLayoutGuide.leadingAnchor, constant: 16),
        ])
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> SurveyButton {
        SurveyButton(
            title: Self.label(title, size: 16, weight: .medium, color: Palette.text),
            background: Palette.option,
            action: action
        )
    }

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    private static func label(_ text: String, size: CGFloat, weight: UIFont.Weight, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font(size, weight)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = 0
        return label
    }

    private func askOther() {
        otherButton?.isHidden = true
        textView.isHidden = false
        sendButton?.isHidden = false
        textView.becomeFirstResponder()
    }

    @objc private func keyboardShown() {
        guard let sendButton, !sendButton.isHidden else { return }
        layoutIfNeeded()
        scroll.scrollRectToVisible(sendButton.convert(sendButton.bounds, to: scroll), animated: true)
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholder.isHidden = !textView.text.isEmpty
        sendButton?.isEnabled = !Survey.cleanCustomText(textView.text.utf16).isEmpty
    }

    override func accessibilityPerformEscape() -> Bool {
        if canClose { onClose() }
        return canClose
    }
}

private final class SurveyButton: UIControl {
    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override var isEnabled: Bool {
        didSet {
            alpha = isEnabled ? 1 : 0.4
            accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
        }
    }

    init(title: UILabel, background: UIColor, action: @escaping () -> Void) {
        super.init(frame: .zero)
        backgroundColor = background
        layer.cornerRadius = 12
        isAccessibilityElement = true
        accessibilityLabel = title.text
        accessibilityTraits = .button
        title.textAlignment = .center
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            title.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
        addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
#endif
