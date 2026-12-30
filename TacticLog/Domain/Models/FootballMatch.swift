import Foundation

/// Which upstream the `football` Edge Function used for a payload. Every
/// provider keeps its own fixture-id space (API-Football ~7 digits,
/// Highlightly ~10), so any stored provider id — journal snapshots included
/// — must stay tagged with the provider that minted it.
enum MatchDataProviderID: String, Codable, Sendable, CaseIterable {
    case apiFootball = "api-football"
    case highlightly
}

/// A football fixture as provided by the external data provider.
/// Contains only official provider data — never user opinions.
struct FootballMatch: Identifiable, Hashable {
    let id: Int
    let providerFixtureId: Int
    let provider: MatchDataProviderID
    let homeTeam: Team
    let awayTeam: Team
    let competition: Competition
    let kickoffDate: Date
    let status: MatchStatus
    let score: MatchScore?
    let venue: String?

    init(
        providerFixtureId: Int,
        provider: MatchDataProviderID = .apiFootball,
        homeTeam: Team,
        awayTeam: Team,
        competition: Competition,
        kickoffDate: Date,
        status: MatchStatus,
        score: MatchScore? = nil,
        venue: String? = nil
    ) {
        self.id = providerFixtureId
        self.providerFixtureId = providerFixtureId
        self.provider = provider
        self.homeTeam = homeTeam
        self.awayTeam = awayTeam
        self.competition = competition
        self.kickoffDate = kickoffDate
        self.status = status
        self.score = score
        self.venue = venue
    }

    func team(on side: TeamSide) -> Team {
        side == .home ? homeTeam : awayTeam
    }
}

/// Announced lineup for one team. A nil formation is a valid state:
/// lineups and formations may be unavailable for a fixture.
struct TeamLineup: Hashable {
    let team: Team
    let formation: Formation?
    let players: [Player]
    let substitutes: [Player]
    let isConfirmed: Bool

    init(
        team: Team,
        formation: Formation?,
        players: [Player],
        substitutes: [Player] = [],
        isConfirmed: Bool = false
    ) {
        self.team = team
        self.formation = formation
        self.players = players
        self.substitutes = substitutes
        self.isConfirmed = isConfirmed
    }

    static let unavailable = TeamLineup(team: Team(id: -1, name: "—", code: "—"), formation: nil, players: [])

    var isAvailable: Bool { !players.isEmpty }
}

/// Provider-side match event (goal, card, substitution, VAR, …).
/// Rendered in the Timeline as official data, distinct from observations.
struct MatchEvent: Identifiable, Hashable {
    let id: Int
    /// Regulation minute (45, 90 …).
    let minute: Int?
    /// Stoppage minutes so 90+3 is rendered and ordered as such, never
    /// summed into 93.
    let addedTime: Int?
    let type: EventType
    let teamSide: TeamSide?
    /// Scorer / carded player; for substitutions the OUTGOING player — the
    /// starter leaving the pitch. Both providers deliver substitutions this
    /// way: API-Football puts the starter in `player`, Highlightly mirrors
    /// it through the proxy.
    let primaryPlayerName: String?
    /// Goal assist; for substitutions the INCOMING player (API-Football's
    /// `assist` / Highlightly's `substituted`, normalized by the proxy).
    let outOrAssistPlayerName: String?
    let detail: String?

    enum EventType: String, Hashable {
        case goal
        case penalty
        case ownGoal = "own_goal"
        case missedPenalty = "missed_penalty"
        case cardYellow = "yellow_card"
        case cardRed = "red_card"
        case substitution
        case varDecision = "var"
        case periodStart = "period_start"
        case periodEnd = "period_end"
        case other
    }

    init(
        id: Int,
        minute: Int?,
        addedTime: Int? = nil,
        type: EventType,
        teamSide: TeamSide?,
        primaryPlayerName: String?,
        outOrAssistPlayerName: String? = nil,
        detail: String?
    ) {
        self.id = id
        self.minute = minute
        self.addedTime = addedTime
        self.type = type
        self.teamSide = teamSide
        self.primaryPlayerName = primaryPlayerName
        self.outOrAssistPlayerName = outOrAssistPlayerName
        self.detail = detail
    }

    /// Goal assist; nil unless the event is a goal.
    var assistName: String? {
        switch type {
        case .goal, .penalty, .ownGoal, .missedPenalty: outOrAssistPlayerName
        default: nil
        }
    }

    /// Player leaving the pitch (`player`, the starter going off); nil
    /// unless the event is a substitution.
    var outPlayerName: String? {
        type == .substitution ? primaryPlayerName : nil
    }

    /// Player joining the pitch (`assist` / `substituted`); nil unless the
    /// event is a substitution.
    var inPlayerName: String? {
        type == .substitution ? outOrAssistPlayerName : nil
    }

    /// Clock label for rows and timeline items: "23" or "90+4".
    var minuteLabel: String? {
        guard let minute else { return nil }
        if let addedTime { return "\(minute)+\(addedTime)" }
        return "\(minute)"
    }
}
