import Foundation

/// `maybe` only shows up while preloading, when `params.*` and `event.*` do not exist yet.
enum TriState: Equatable {
    case no, maybe, yes
}

struct EvaluationContext {
    var user: [String: JSONValue] = [:]
    var device: [String: JSONValue] = [:]
    var params: [String: JSONValue] = [:]
    var event: [String: JSONValue] = [:]
    var occurrences: OccurrenceMap = [:]
    /// Milliseconds since epoch.
    var now: Double
}

/// Audience filters of CONTRATO §2. Unknown operator or shape is `false`.
enum ConditionEvaluator {
    private static let maxDepth = 5
    private static let maxLeaves = 50
    private static let forbiddenKeys: Set<String> = ["__proto__", "constructor", "prototype"]
    private static let versionFields: Set<String> = ["device.appVersion", "device.osVersion", "device.sdkVersion"]
    private static let trueWhenAbsent: Set<String> = ["not_exists", "is_not", "not_contains", "not_in"]

    static func evaluate(_ condition: JSONValue?, _ context: EvaluationContext) -> Bool {
        run(condition, context, preload: false) == .yes
    }

    static func evaluateForPreload(_ condition: JSONValue?, _ context: EvaluationContext) -> TriState {
        run(condition, context, preload: true)
    }

    private static func run(_ condition: JSONValue?, _ context: EvaluationContext, preload: Bool) -> TriState {
        guard let condition, condition != .null else { return .yes }
        var leaves = 0
        guard withinLimits(condition, depth: 1, leaves: &leaves) else { return .no }
        return node(condition, context, preload: preload)
    }

    private static func withinLimits(_ node: JSONValue, depth: Int, leaves: inout Int) -> Bool {
        if depth > maxDepth { return false }
        if let children = node["conditions"]?.arrayValue {
            for child in children where !withinLimits(child, depth: depth + 1, leaves: &leaves) {
                return false
            }
            return true
        }
        leaves += 1
        return leaves <= maxLeaves
    }

    private static func node(_ value: JSONValue, _ context: EvaluationContext, preload: Bool) -> TriState {
        guard let object = value.objectValue else { return .no }
        guard let opValue = object["op"] else { return leaf(object, context, preload: preload) }
        guard let op = opValue.stringValue, op == "AND" || op == "OR",
              let children = object["conditions"]?.arrayValue else { return .no }
        if children.isEmpty { return .yes }
        let results = children.map { node($0, context, preload: preload) }
        let decisive: TriState = op == "OR" ? .yes : .no
        if results.contains(decisive) { return decisive }
        if results.contains(.maybe) { return .maybe }
        return op == "OR" ? .no : .yes
    }

    private static func leaf(_ node: [String: JSONValue], _ context: EvaluationContext, preload: Bool) -> TriState {
        let op = node["operator"]?.stringValue
        let expected = node["value"] ?? .null

        if let event = node["event"]?.stringValue {
            if preload { return .maybe }
            guard let window = node["window"]?.stringValue,
                  let count = Occurrences.count(context.occurrences[event], window: window, now: context.now)
            else { return .no }
            return apply(op, .number(Double(count)), expected) ? .yes : .no
        }

        guard let field = node["field"]?.stringValue else { return .no }
        let parts = field.components(separatedBy: ".")
        let path = Array(parts.dropFirst())
        guard !path.isEmpty, !path.contains(where: forbiddenKeys.contains) else { return .no }

        let scope: [String: JSONValue]
        switch parts[0] {
        case "user": scope = context.user
        case "device": scope = context.device
        case "params": scope = context.params
        case "event": scope = context.event
        default: return .no
        }
        if preload, parts[0] == "params" || parts[0] == "event" { return .maybe }

        var actual: JSONValue? = scope[path[0]]
        for key in path.dropFirst() { actual = actual?[key] }
        if actual == nil, parts[0] == "device",
           let since = Occurrences.timeSince(path.joined(separator: "."), context.occurrences, now: context.now) {
            actual = .number(Double(since))
        }
        return apply(op, actual ?? .null, expected, asVersion: versionFields.contains(field)) ? .yes : .no
    }

    private static func contains(_ actual: JSONValue, _ expected: JSONValue) -> Bool {
        if let items = actual.arrayValue { return items.contains { Comparison.looseEquals($0, expected) } }
        guard let text = actual.stringValue, let part = expected.stringValue else { return false }
        return Comparison.contains(text, part)
    }

    private static func apply(_ op: String?, _ actual: JSONValue, _ expected: JSONValue, asVersion: Bool = false) -> Bool {
        guard let op else { return false }
        let known = [
            "is", "is_not", "contains", "not_contains", "starts_with", "ends_with",
            "gt", "gte", "lt", "lte", "in", "not_in", "exists", "not_exists",
        ]
        guard known.contains(op) else { return false }
        if actual == .null { return trueWhenAbsent.contains(op) }

        func order(_ test: (Int) -> Bool) -> Bool {
            Comparison.compare(actual, expected, asVersion: asVersion).map(test) ?? false
        }
        func texts(_ test: (String, String) -> Bool) -> Bool {
            guard let a = actual.stringValue, let b = expected.stringValue else { return false }
            return test(a, b)
        }

        switch op {
        case "is": return Comparison.looseEquals(actual, expected)
        case "is_not": return !Comparison.looseEquals(actual, expected)
        case "contains": return contains(actual, expected)
        case "not_contains": return !contains(actual, expected)
        case "starts_with": return texts(Comparison.hasPrefix)
        case "ends_with": return texts(Comparison.hasSuffix)
        case "gt": return order { $0 > 0 }
        case "gte": return order { $0 >= 0 }
        case "lt": return order { $0 < 0 }
        case "lte": return order { $0 <= 0 }
        case "in": return expected.arrayValue?.contains { Comparison.looseEquals(actual, $0) } ?? false
        case "not_in": return expected.arrayValue.map { !$0.contains { Comparison.looseEquals(actual, $0) } } ?? false
        case "exists": return true
        default: return false
        }
    }
}
