import Foundation

/// A normalized coordinate on the tactical pitch.
/// x and y are always within 0...1, origin at the top-left of a vertical
/// pitch that attacks upward. Absolute screen coordinates are never stored,
/// so a saved arrangement renders identically on every screen size.
struct NormalizedPoint: Codable, Hashable {
    let x: Double
    let y: Double

    /// Clamps inputs outside the unit square; NaN falls back to the center.
    init(x: Double, y: Double) {
        func sanitize(_ value: Double) -> Double {
            guard value.isFinite else { return 0.5 }
            return min(max(value, 0), 1)
        }
        self.x = sanitize(x)
        self.y = sanitize(y)
    }

    static let center = NormalizedPoint(x: 0.5, y: 0.5)
}

/// A player placed on the tactical board.
struct PlacedPlayer: Codable, Hashable, Identifiable {
    let playerId: Int
    let shirtNumber: Int?
    let name: String
    var position: NormalizedPoint

    var id: Int { playerId }

    init(playerId: Int, shirtNumber: Int?, name: String, position: NormalizedPoint) {
        self.playerId = playerId
        self.shirtNumber = shirtNumber
        self.name = name
        self.position = position
    }
}

/// Tactical game phases a snapshot can belong to. A team may hold several
/// snapshots within the same phase.
enum GamePhase: String, Codable, CaseIterable, Identifiable {
    case initialFormation = "initial_formation"
    case inPossession = "in_possession"
    case outOfPossession = "out_of_possession"
    case attackingTransition = "attacking_transition"
    case defensiveTransition = "defensive_transition"
    case setPieces = "set_pieces"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .initialFormation: "Initial Formation"
        case .inPossession: "In Possession"
        case .outOfPossession: "Out of Possession"
        case .attackingTransition: "Attacking Transition"
        case .defensiveTransition: "Defensive Transition"
        case .setPieces: "Set Pieces"
        }
    }
}

/// Kind of an arrow annotation drawn on the pitch.
enum ArrowKind: String, Codable {
    case movement
    case pass
    case run
}

/// Shape kinds used for zones and highlighted areas.
enum ShapeKind: String, Codable {
    case rectangle
    case ellipse
    /// Free-form polygon through the given points.
    case polygon
}

/// Drawing annotation stored with a snapshot. All geometry is normalized.
enum BoardAnnotation: Codable, Hashable {
    /// Arrow through 2+ points. Style derives from `kind`:
    /// pass = dashed, run = curved, movement = solid.
    case arrow(kind: ArrowKind, points: [NormalizedPoint], colorHex: UInt32?)
    /// Defensive zone outline.
    case zone(shape: ShapeKind, points: [NormalizedPoint], label: String?)
    /// Highlighted area with translucent fill.
    case highlight(shape: ShapeKind, points: [NormalizedPoint], colorHex: UInt32?)
}

/// The complete, serializable content of a tactical board at save time.
/// Bumped `schemaVersion` guards future payload migrations.
struct SnapshotPayload: Codable, Hashable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let formationLabel: String?
    let players: [PlacedPlayer]
    let annotations: [BoardAnnotation]

    init(
        schemaVersion: Int = SnapshotPayload.currentSchemaVersion,
        formationLabel: String?,
        players: [PlacedPlayer],
        annotations: [BoardAnnotation]
    ) {
        self.schemaVersion = schemaVersion
        self.formationLabel = formationLabel
        self.players = players
        self.annotations = annotations
    }
}

/// A saved tactical arrangement. Snapshots are saved explicitly by the user,
/// never automatically on every drag.
struct TacticalSnapshot: Identifiable, Hashable {
    let id: UUID
    let journalId: UUID
    let teamSide: TeamSide
    let minute: Int?
    /// Stoppage/extra minutes so a snapshot can represent 45+3 / 90+5.
    let addedTime: Int?
    let phase: GamePhase
    let payload: SnapshotPayload
    let note: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        journalId: UUID,
        teamSide: TeamSide,
        minute: Int?,
        addedTime: Int? = nil,
        phase: GamePhase,
        payload: SnapshotPayload,
        note: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.journalId = journalId
        self.teamSide = teamSide
        self.minute = minute
        self.addedTime = minute == nil ? nil : addedTime
        self.phase = phase
        self.payload = payload
        self.note = note
        self.createdAt = createdAt
    }
}

/// Clock labels shared by notes and snapshots: renders stoppage time the
/// way football minutes are written (`45+3`), plain minutes unchanged.
enum MatchClock {
    static func label(minute: Int?, addedTime: Int?) -> String? {
        guard let minute else { return nil }
        if let addedTime, addedTime > 0 { return "\(minute)+\(addedTime)" }
        return "\(minute)"
    }
}

extension MatchNote {
    /// `"67"`, `"45+3"`, or `nil` when unanchored.
    var timeLabel: String? { MatchClock.label(minute: minute, addedTime: addedTime) }
}

extension TacticalSnapshot {
    var timeLabel: String? { MatchClock.label(minute: minute, addedTime: addedTime) }
}
