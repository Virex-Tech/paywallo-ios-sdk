import Foundation

/// Web → native messages of bridge v2 (CONTRATO §5). Unknown types are ignored.
struct BridgeMessageV2: Equatable {
    enum Body: Equatable {
        case ready, close, restore, requestReview
        case purchase(productId: String, closeOnSuccess: Bool, reminder: TrialReminder? = nil)
        case openURL(String, inApp: Bool)
        case customCallback(callbackId: String, name: String, variables: [String: JSONValue])
        case formResponse(formId: String, answers: [String: JSONValue])
        case haptic(String)
        case customAction(name: String)
        case customPlacement(name: String, params: [String: JSONValue])
        case setUserAttributes([String: JSONValue])
        case requestPermission(String)
        case pageView(pageId: String, pageName: String, index: Int)
    }

    let id: String?
    let body: Body

    /// What the page may ask of this SDK, sent in `context`.
    static let capabilities = [
        "purchase-outcome", "purchase-stay-open", "custom-callback", "form-response", "open-url-mode",
    ]
    private static let maxCallbackValues = 20

    private static let hapticStyles: Set<String> = [
        "light", "medium", "heavy", "soft", "rigid", "success", "warning", "error", "selection",
    ]

    static func parse(_ raw: String) -> BridgeMessageV2? {
        guard let data = raw.data(using: .utf8),
              let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              let type = message["type"]?.stringValue else { return nil }
        let payload = message["payload"]?.objectValue ?? [:]
        func text(_ key: String) -> String? {
            payload[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }

        let body: Body?
        switch type {
        case "ready": body = .ready
        case "close": body = .close
        case "restore": body = .restore
        case "request-review": body = .requestReview
        case "purchase":
            // Only the boolean `false` keeps the paywall open.
            let closes = payload["closeOnSuccess"] != .bool(false)
            let reminder = TrialReminder(payload["trialReminder"])
            body = text("productId").map { .purchase(productId: $0, closeOnSuccess: closes, reminder: reminder) }
        case "open-url":
            let inApp = payload["mode"] == .string("in-app")
            body = text("url").map { .openURL($0, inApp: inApp) }
        case "custom-callback":
            if let callbackId = text("callbackId"), let name = text("name"), PlacementName.isIdentifier(name) {
                let variables = callbackValues(payload["variables"])
                body = .customCallback(callbackId: callbackId, name: name, variables: variables)
            } else {
                body = nil
            }
        case "form-response":
            let answers = (payload["answers"]?.objectValue ?? [:]).filter { isAnswer($0.value) }
            body = answers.isEmpty ? nil : text("formId").map { .formResponse(formId: $0, answers: answers) }
        case "haptic":
            let style = text("style") ?? ""
            body = .haptic(hapticStyles.contains(style) ? style : "light")
        case "custom-action": body = text("name").map { .customAction(name: $0) }
        case "custom-placement":
            body = text("name").map { .customPlacement(name: $0, params: payload["params"]?.objectValue ?? [:]) }
        case "set-user-attributes": body = .setUserAttributes(payload["attributes"]?.objectValue ?? [:])
        case "request-permission": body = text("permission").map { .requestPermission($0) }
        case "page-view":
            let index = payload["index"]?.numberValue ?? 0
            body = .pageView(
                pageId: text("pageId") ?? "",
                pageName: text("pageName") ?? "",
                index: abs(index) < 1_000_000 ? Int(index) : 0
            )
        default: body = nil
        }

        let id: String?
        switch message["id"] {
        case .string(let value)?: id = value.isEmpty ? nil : value
        case .number(let value)?: id = String(value)
        default: id = nil
        }
        return body.map { BridgeMessageV2(id: id, body: $0) }
    }

    /// `variables` and `data` of the callbacks: text, numbers and booleans, up to 20 keys.
    static func callbackValues(_ value: JSONValue?) -> [String: JSONValue] {
        let valid = (value?.objectValue ?? [:]).filter { isScalar($0.value) }.sorted { $0.key < $1.key }
        return Dictionary(uniqueKeysWithValues: valid.prefix(maxCallbackValues).map { ($0.key, $0.value) })
    }

    private static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .string(let text): return text.utf16.count <= 500
        case .number, .bool: return true
        case .null, .array, .object: return false
        }
    }

    private static func isAnswer(_ value: JSONValue) -> Bool {
        guard let list = value.arrayValue else { return isScalar(value) }
        return list.allSatisfy { $0.stringValue != nil && isScalar($0) }
    }

    /// Native → web. Retries for up to 5 s until the renderer registers the receiver.
    static func script(type: String, data: JSONValue) -> String {
        let message: JSONValue = .object(["type": .string(type), "data": data])
        let json = (try? JSONEncoder().encode(message)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        // JSON is not safe JS: U+2028/2029 break the literal on old engines and "<" can
        // close a script tag.
        let literal = json
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return "(function(){var d=\(literal),a=0;function t(){if(window.receiveNativeMessage)"
            + "{window.receiveNativeMessage(d);return;}if(++a<50){setTimeout(t,100);}}t();})();true;"
    }
}

/// `open-url`: https, mailto, stores and the scheme the app registered. Nothing else.
enum PaywallURLPolicy {
    private static let allowed: Set<String> = ["https", "mailto", "itms-apps", "market"]
    private static let blocked: Set<String> = [
        "javascript", "file", "intent", "data", "blob", "content", "about", "http",
    ]

    static func canOpen(_ url: URL, appSchemes: Set<String>) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if allowed.contains(scheme) { return true }
        return !blocked.contains(scheme) && appSchemes.contains(scheme)
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443) }
        return a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && port(a) == port(b)
    }
}

/// `status` of `permissionResult`: what the system says, or "unsupported" for anything but
/// notifications and when it could not be asked.
enum PaywallPermission {
    static func status(_ permission: String, request: () async -> PushPermissionStatus?) async -> String {
        guard permission == "notification" || permission == "notifications" else { return "unsupported" }
        return await request()?.rawValue ?? "unsupported"
    }
}

enum PaywallNotice: CaseIterable {
    case purchasePending, purchaseFailed, restoreEmpty
    case previewInvalid, previewUnavailable, previewBusy, previewPurchase, previewAction

    func text(language: String) -> String {
        let table: [String]
        switch language.prefix(2).lowercased() {
        case "pt":
            table = [
                "Sua compra está pendente de aprovação.",
                "Não foi possível concluir a compra. Tente novamente.",
                "Nenhuma compra para restaurar.",
                "Prévia inválida ou vencida",
                "Não foi possível abrir a prévia agora.",
                "Feche o paywall aberto para ver a prévia.",
                "Compras ficam desativadas na prévia.",
                "Essa ação não funciona na prévia.",
            ]
        case "es":
            table = [
                "Tu compra está pendiente de aprobación.",
                "No se pudo completar la compra. Inténtalo de nuevo.",
                "No hay compras para restaurar.",
                "Vista previa no válida o vencida",
                "No se pudo abrir la vista previa ahora.",
                "Cierra el paywall abierto para ver la vista previa.",
                "Las compras están desactivadas en la vista previa.",
                "Esta acción no funciona en la vista previa.",
            ]
        default:
            table = [
                "Your purchase is pending approval.",
                "The purchase could not be completed. Please try again.",
                "There are no purchases to restore.",
                "This preview is invalid or has expired",
                "The preview could not be opened right now.",
                "Close the open paywall to see the preview.",
                "Purchases are disabled in the preview.",
                "This action does not work in the preview.",
            ]
        }
        switch self {
        case .purchasePending: return table[0]
        case .purchaseFailed: return table[1]
        case .restoreEmpty: return table[2]
        case .previewInvalid: return table[3]
        case .previewUnavailable: return table[4]
        case .previewBusy: return table[5]
        case .previewPurchase: return table[6]
        case .previewAction: return table[7]
        }
    }
}
