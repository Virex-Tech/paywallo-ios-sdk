import Foundation

struct StoredAssignment: Codable, Equatable {
    let audienceId: String
    let epoch: Int
    var variantId: String
    let assignedAt: String
    var synced: Bool
}

struct PlacementState: Codable {
    struct Hits: Codable {
        var total: Int
        var times: [Double]
    }

    var installedAt: Double
    var views: Int = 0
    var lastViewAt: Double?
    var occurrences: OccurrenceMap = [:]
    var hits: [String: Hits] = [:]
    var assignments: [String: StoredAssignment] = [:]
    /// Surveys already shown. Optional: state saved by an older version does not have it.
    var surveys: [String: Bool]?
    /// New install not seen on screen yet: the process may die before that.
    var installPending: Bool?
}

/// Frequency limits, occurrences and sticky assignments, persisted as one snapshot.
@MainActor
final class PlacementStore {
    static let storageKey = "@paywallo:placements_state"
    private static let maxHitTimes = 500

    private let storage: NativeStorage
    private(set) var state = PlacementState(installedAt: 0)
    private(set) var isFirstLaunch = false
    /// Bumped by `clear()`: calls in flight compare it before writing.
    private(set) var generation = 0

    init(storage: NativeStorage) {
        self.storage = storage
    }

    /// `firstSeen` is the SDK's first-run date when the app already ran an older version.
    func load(firstSeen: Date?, isNewInstall: Bool, now: Date = Date()) {
        let raw = storage.get(Self.storageKey)
        if let data = raw?.data(using: .utf8),
           let saved = try? JSONDecoder().decode(PlacementState.self, from: data) {
            state = saved
            isFirstLaunch = saved.installPending == true
            return
        }
        // Corrupted state starts over, but is not a new install.
        isFirstLaunch = raw == nil && isNewInstall
        state = PlacementState(installedAt: (firstSeen ?? now).timeIntervalSince1970 * 1000)
        if isFirstLaunch { state.installPending = true }
        persist()
    }

    /// `app_install` is going out: the next launch is not the first one anymore.
    func installShown() {
        guard state.installPending != nil else { return }
        state.installPending = nil
        persist()
    }

    func recordOccurrence(_ name: String, at: Double) {
        state.occurrences[name] = Occurrences.add(state.occurrences[name], at: at)
        persist()
    }

    /// `true` while the audience limit still allows one more exposure.
    func allows(_ audienceId: String, _ limit: FrequencyLimit?, now: Double) -> Bool {
        guard let limit else { return true }
        let hits = state.hits[audienceId]
        if limit.unit == "ever" { return (hits?.total ?? 0) < limit.count }
        let unit = limit.unit == "minute" ? 60_000 : Occurrences.windowMs[limit.unit]
        guard let unit else { return false }
        let since = now - unit * Double(limit.every ?? 1)
        return (hits?.times.filter { $0 > since }.count ?? 0) < limit.count
    }

    func recordHit(_ audienceId: String, at: Double) {
        var hits = state.hits[audienceId] ?? PlacementState.Hits(total: 0, times: [])
        hits.total += 1
        hits.times = Array((hits.times + [at]).suffix(Self.maxHitTimes))
        state.hits[audienceId] = hits
        persist()
    }

    func recordView(at: Double) {
        state.views += 1
        state.lastViewAt = at
        persist()
    }

    func setAssignment(_ assignment: StoredAssignment) {
        state.assignments[assignment.audienceId] = assignment
        persist()
    }

    /// `false` when already shown, or when the call comes from before a `clear()`.
    func claimSurvey(_ key: String, generation: Int) -> Bool {
        guard generation == self.generation, state.surveys?[key] == nil else { return false }
        state.surveys = (state.surveys ?? [:]).merging([key: true]) { _, new in new }
        persist()
        return true
    }

    /// reset()/deleteUserData(): assignments, limits, occurrences and surveys start over.
    func clear() {
        generation += 1
        state = PlacementState(installedAt: state.installedAt)
        isFirstLaunch = false
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(state), let json = String(data: data, encoding: .utf8) else { return }
        storage.set(Self.storageKey, value: json)
    }
}
