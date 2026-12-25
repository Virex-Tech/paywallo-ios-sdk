import Foundation

/// Survey of a paywall (CONTRATO §8), shown after the result is already decided.
struct Survey: Equatable {
    enum Moment: String {
        case close, purchase
    }

    struct Option: Equatable {
        let id: String
        let title: String
    }

    static let other = "other"
    private static let maxCustomText = 500

    let id: String
    let showOn: Moment
    let title: String
    let message: String?
    var options: [Option]
    let allowOther: Bool
    let showClose: Bool
    let percentage: Double

    /// Only the well formed ones, one per moment at most.
    static func parse(_ value: JSONValue?) -> [Survey] {
        var seen: Set<Moment> = []
        return (value?.arrayValue ?? []).compactMap(Survey.init(json:)).filter { seen.insert($0.showOn).inserted }
    }

    private init?(json: JSONValue) {
        func filled(_ value: JSONValue?) -> String? {
            value?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let id = filled(json["id"]), let title = filled(json["title"]),
              let showOn = json["showOn"]?.stringValue.flatMap(Moment.init(rawValue:)),
              let percentage = json["percentage"]?.numberValue,
              let items = json["options"]?.arrayValue else { return nil }
        let options = items.compactMap { item -> Option? in
            guard let id = filled(item["id"]), let title = filled(item["title"]) else { return nil }
            return Option(id: id, title: title)
        }
        let allowOther = json["allowOther"] == .bool(true)
        if options.isEmpty, !allowOther { return nil }
        self.id = id
        self.showOn = showOn
        self.title = title
        self.message = filled(json["message"])
        self.options = options
        self.allowOther = allowOther
        // Without the field the user may leave: an odd config never traps anyone.
        self.showClose = json["showClose"] != .bool(false)
        self.percentage = percentage
    }

    func isDrawn(for distinctId: String) -> Bool {
        Double(Murmur3.bucket(distinctId: distinctId, key: "survey:\(id)")) < percentage
    }

    /// Same as the server: NUL and lone surrogates out, trimmed, then cut at 500 code points.
    /// Takes UTF-16 because a Swift `String` would already have replaced the lone surrogates.
    static func cleanCustomText<Units: Sequence>(_ units: Units) -> String where Units.Element == UInt16 {
        var decoder = UTF16()
        var iterator = units.makeIterator()
        var scalars: [Unicode.Scalar] = []
        decoding: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): if scalar.value != 0 { scalars.append(scalar) }
            case .emptyInput: break decoding
            case .error: continue decoding
            }
        }
        guard let first = scalars.firstIndex(where: { !isBlank($0) }),
              let last = scalars.lastIndex(where: { !isBlank($0) }) else { return "" }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars[first...last].prefix(maxCustomText))
        return String(text)
    }

    /// What JavaScript's `trim()` removes.
    private static func isBlank(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.properties.isWhitespace && scalar.value != 0x85) || scalar.value == 0xfeff
    }
}

struct SurveyLabels {
    let other: String
    let send: String
    let close: String
    let placeholder: String

    init(language: String) {
        let table: [String]
        switch language.prefix(2).lowercased() {
        case "pt": table = ["Outro", "Enviar", "Fechar", "Conte o motivo"]
        case "es": table = ["Otro", "Enviar", "Cerrar", "Cuéntanos más"]
        default: table = ["Other", "Send", "Close", "Tell us more"]
        }
        other = table[0]
        send = table[1]
        close = table[2]
        placeholder = table[3]
    }
}
