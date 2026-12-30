import Foundation

/// Match status coming from the data provider.
/// This is strictly about the fixture itself and is independent of the
/// user's personal analysis phase (see `AnalysisPhase`).
enum MatchStatus: Hashable {
    case scheduled
    case live(minute: Int?, elapsed: Int?)
    case halftime
    case finished
    case postponed
    case cancelled
    /// Started but called off for good (weather, pitch, incidents) — the
    /// result stands and the fixture will not be replayed.
    case abandoned

    var isLive: Bool {
        switch self {
        case .live, .halftime: true
        default: false
        }
    }

    var isFinished: Bool {
        if case .finished = self { return true }
        return false
    }

    /// Display minute for live badges, e.g. "64'".
    var displayMinute: String? {
        switch self {
        case .live(let minute, let elapsed):
            let value = elapsed ?? minute
            return value.map { "\($0)'" }
        case .halftime: return "45+'"
        case .finished: return "FT"
        default: return nil
        }
    }

    /// Stable textual form stored with journal snapshots (`MatchSnapshotInfo`)
    /// so My Journal can show match state without a provider round-trip.
    var snapshotRawValue: String {
        switch self {
        case .scheduled: "scheduled"
        case .live: "live"
        case .halftime: "halftime"
        case .finished: "finished"
        case .postponed: "postponed"
        case .cancelled: "cancelled"
        case .abandoned: "abandoned"
        }
    }
}

/// Final or current score of a fixture.
struct MatchScore: Hashable {
    let home: Int
    let away: Int

    var display: String { "\(home) - \(away)" }
}
