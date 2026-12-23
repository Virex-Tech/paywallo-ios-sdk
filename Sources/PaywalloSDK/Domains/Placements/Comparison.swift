import Foundation

/// Comparisons of CONTRATO §2. They must give the same result as the TypeScript engine:
/// text is compared by UTF-16 code units (Swift's `==` would equate composed and
/// decomposed accents), and digits are ASCII only.
enum Comparison {
    static func sameText(_ a: String, _ b: String) -> Bool {
        a.utf16.elementsEqual(b.utf16)
    }

    static func contains(_ text: String, _ part: String) -> Bool {
        let haystack = Array(text.utf16)
        let needle = Array(part.utf16)
        if needle.isEmpty { return true }
        guard needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { start in
            haystack[start..<(start + needle.count)].elementsEqual(needle)
        }
    }

    static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
        text.utf16.starts(with: prefix.utf16)
    }

    static func hasSuffix(_ text: String, _ suffix: String) -> Bool {
        Array(text.utf16).reversed().starts(with: Array(suffix.utf16).reversed())
    }

    private static func isDigits<S: Collection>(_ bytes: S) -> Bool where S.Element == UInt8 {
        !bytes.isEmpty && bytes.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// Only `^-?\d+(\.\d+)?$` counts as a number written as text.
    static func toNumber(_ value: JSONValue) -> Double? {
        switch value {
        case .number(let number): return number
        case .string(let text):
            var body = Array(text.utf8)[...]
            if body.first == UInt8(ascii: "-") { body = body.dropFirst() }
            let parts = body.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
            guard parts.count <= 2, parts.allSatisfy({ isDigits($0) }) else { return nil }
            return Double(text)
        default: return nil
        }
    }

    private static func booleanText(_ value: JSONValue) -> String? {
        switch value {
        case .bool(let flag): return flag ? "true" : "false"
        case .string(let text): return sameText(text, "true") || sameText(text, "false") ? text : nil
        default: return nil
        }
    }

    static func looseEquals(_ actual: JSONValue, _ expected: JSONValue) -> Bool {
        if actual.boolValue != nil || expected.boolValue != nil {
            guard let left = booleanText(actual), let right = booleanText(expected) else { return false }
            return sameText(left, right)
        }
        if actual.numberValue != nil || expected.numberValue != nil {
            guard let left = toNumber(actual), let right = toNumber(expected) else { return false }
            return left == right
        }
        guard let left = actual.stringValue, let right = expected.stringValue else { return false }
        return sameText(left, right)
    }

    private static func versionParts(_ value: JSONValue) -> [Double]? {
        let text: String
        switch value {
        case .string(let string): text = string
        case .number(let number):
            text = number == number.rounded() && number.magnitude < 1e15 ? String(Int64(number)) : String(number)
        default: return nil
        }
        let head = Array(text.utf8).prefix { $0 != UInt8(ascii: "-") && $0 != UInt8(ascii: "+") }
        var parts: [Double] = []
        for part in head.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false) {
            guard isDigits(part), let number = Double(String(decoding: part, as: UTF8.self)) else { return nil }
            parts.append(number)
        }
        return parts
    }

    private static func compareVersions(_ actual: JSONValue, _ expected: JSONValue) -> Int? {
        guard let left = versionParts(actual), let right = versionParts(expected) else { return nil }
        for i in 0..<max(left.count, right.count) {
            let a = i < left.count ? left[i] : 0
            let b = i < right.count ? right[i] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
    }

    /// Milliseconds since epoch for ISO-8601 **with** offset, milliseconds optional.
    static func isoTime(_ value: JSONValue) -> Double? {
        guard let text = value.stringValue else { return nil }
        let chars = Array(text.utf8)
        var index = 0

        func number(_ length: Int) -> Int? {
            guard index + length <= chars.count else { return nil }
            var result = 0
            for byte in chars[index..<(index + length)] {
                guard byte >= 48, byte <= 57 else { return nil }
                result = result * 10 + Int(byte - 48)
            }
            index += length
            return result
        }
        func literal(_ expected: Character) -> Bool {
            guard index < chars.count, chars[index] == expected.asciiValue else { return false }
            index += 1
            return true
        }

        guard let year = number(4), literal("-"), let month = number(2), literal("-"), let day = number(2),
              literal("T"), let hour = number(2), literal(":"), let minute = number(2), literal(":"),
              let second = number(2) else { return nil }

        var millis = 0
        if literal(".") {
            var digits = 0
            while digits < 3, let digit = number(1) {
                millis = millis * 10 + digit
                digits += 1
            }
            guard digits > 0 else { return nil }
            for _ in digits..<3 { millis *= 10 }
        }

        var offsetMinutes = 0
        if !literal("Z") {
            let sign: Int
            if literal("+") { sign = 1 } else if literal("-") { sign = -1 } else { return nil }
            guard let hours = number(2), literal(":"), let minutes = number(2), hours <= 23, minutes <= 59 else { return nil }
            offsetMinutes = sign * (hours * 60 + minutes)
        }
        guard index == chars.count, (1...12).contains(month), (1...31).contains(day), minute <= 59, second <= 59,
              hour <= 23 || (hour == 24 && minute == 0 && second == 0 && millis == 0) else { return nil }

        // Days from civil date (proleptic Gregorian); an overflowing day rolls into the next
        // month, as `Date.parse` does.
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        let seconds = days * 86_400 + hour * 3600 + (minute - offsetMinutes) * 60 + second
        return Double(seconds * 1000 + millis)
    }

    /// -1, 0 or 1; `nil` when the two cannot be compared.
    static func compare(_ actual: JSONValue, _ expected: JSONValue, asVersion: Bool) -> Int? {
        if asVersion { return compareVersions(actual, expected) }
        let left: Double
        let right: Double
        if let a = isoTime(actual), let b = isoTime(expected) {
            (left, right) = (a, b)
        } else if let a = toNumber(actual), let b = toNumber(expected) {
            (left, right) = (a, b)
        } else {
            return nil
        }
        return left == right ? 0 : (left < right ? -1 : 1)
    }
}
