import Foundation

/// Placement occurrences on the device: one-hour buckets plus the total.
struct OccurrenceRecord: Codable, Equatable {
    var total: Int
    var last: Double
    var buckets: [String: Int]
}

typealias OccurrenceMap = [String: OccurrenceRecord]

enum Occurrences {
    private static let hourMs: Double = 3_600_000
    private static let dayMs: Double = 24 * 3_600_000
    private static let retentionMs: Double = 31 * 24 * 3_600_000

    static let windowMs: [String: Double] = [
        "hour": hourMs, "day": dayMs, "week": 7 * dayMs, "month": 30 * dayMs,
    ]

    static func add(_ record: OccurrenceRecord?, at: Double) -> OccurrenceRecord {
        var buckets = (record?.buckets ?? [:]).filter { hour, _ in
            (Double(hour) ?? 0) * hourMs + hourMs > at - retentionMs
        }
        buckets[String(Int64((at / hourMs).rounded(.down))), default: 0] += 1
        return OccurrenceRecord(total: (record?.total ?? 0) + 1, last: max(record?.last ?? 0, at), buckets: buckets)
    }

    /// Rolling window; the bucket on the edge counts whole. `nil` = unknown window.
    static func count(_ record: OccurrenceRecord?, window: String, now: Double) -> Int? {
        if window == "install" { return record?.total ?? 0 }
        guard let size = windowMs[window] else { return nil }
        return (record?.buckets ?? [:]).reduce(0) { sum, entry in
            (Double(entry.key) ?? 0) * hourMs + hourMs > now - size ? sum + entry.value : sum
        }
    }

    /// `device.{days,hours,minutes}Since_<event>`, rounded down; `nil` if it never happened.
    static func timeSince(_ key: String, _ occurrences: OccurrenceMap, now: Double) -> Int? {
        let units: [(prefix: String, ms: Double)] = [
            ("daysSince_", dayMs), ("hoursSince_", hourMs), ("minutesSince_", 60_000),
        ]
        guard let unit = units.first(where: { key.hasPrefix($0.prefix) }),
              let record = occurrences[String(key.dropFirst(unit.prefix.count))] else { return nil }
        return Int((max(0, now - record.last) / unit.ms).rounded(.down))
    }
}
