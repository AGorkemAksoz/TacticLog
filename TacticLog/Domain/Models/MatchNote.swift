import Foundation

/// Primary, single-select category of a personal observation.
enum ObservationCategory: String, Codable, CaseIterable, Identifiable {
    case attackingOrganization = "attacking_organization"
    case defensiveOrganization = "defensive_organization"
    case pressing
    case transitionPlay = "transition_play"
    case playerRole = "player_role"
    case formationChange = "formation_change"
    case setPieces = "set_pieces"
    case general = "general"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .attackingOrganization: "Attacking Organization"
        case .defensiveOrganization: "Defensive Organization"
        case .pressing: "Pressing"
        case .transitionPlay: "Transition Play"
        case .playerRole: "Player Role"
        case .formationChange: "Formation Change"
        case .setPieces: "Set Pieces"
        case .general: "General Observation"
        }
    }

    var symbolName: String {
        switch self {
        case .attackingOrganization: "arrow.up.forward"
        case .defensiveOrganization: "shield.lefthalf.filled"
        case .pressing: "figure.press"
        case .transitionPlay: "arrow.triangle.swap"
        case .playerRole: "person.fill"
        case .formationChange: "square.stack.3d.up"
        case .setPieces: "sportscourt"
        case .general: "eye"
        }
    }
}

/// Optional additional tags that can be multi-selected on an observation.
enum ObservationTag: String, Codable, CaseIterable, Identifiable {
    case highPress = "high_press"
    case lowBlock = "low_block"
    case buildUp = "build_up"
    case width
    case halfSpace = "half_space"
    case midfieldOverload = "midfield_overload"
    case invertedFullback = "inverted_fullback"
    case counterAttack = "counter_attack"
    case pressingTrap = "pressing_trap"
    case restDefense = "rest_defense"

    var id: String { rawValue }

    var title: String {
        rawValue
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

/// A user-created tactical observation tied to a journal entry.
/// Personal data — never presented as official provider information.
struct MatchNote: Identifiable, Hashable {
    let id: UUID
    let journalId: UUID
    let minute: Int?
    /// Stoppage/extra minutes so an entry can represent 45+3 / 90+5.
    /// Only meaningful together with `minute`.
    let addedTime: Int?
    let category: ObservationCategory
    let additionalTags: [ObservationTag]
    let teamRef: ObservedTeam
    let playerRef: PlayerReference?
    let content: String
    let createdAt: Date

    init(
        id: UUID = UUID(),
        journalId: UUID,
        minute: Int?,
        addedTime: Int? = nil,
        category: ObservationCategory,
        additionalTags: [ObservationTag] = [],
        teamRef: ObservedTeam = .both,
        playerRef: PlayerReference? = nil,
        content: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.journalId = journalId
        self.minute = minute
        self.addedTime = minute == nil ? nil : addedTime
        self.category = category
        self.additionalTags = additionalTags
        self.teamRef = teamRef
        self.playerRef = playerRef
        self.content = content
        self.createdAt = createdAt
    }

    /// A light-weight snapshot of the referenced player so the note remains
    /// readable even if provider data later changes or disappears.
    struct PlayerReference: Codable, Hashable {
        let playerId: Int
        let name: String
        let shirtNumber: Int?
        let side: TeamSide
    }
}
