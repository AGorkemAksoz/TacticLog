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
    let isConfirmed: Bool

    init(team: Team, formation: Formation?, players: [Player], isConfirmed: Bool = false) {
        self.team = team
        self.formation = formation
        self.players = players
        self.isConfirmed = isConfirmed
    }

    static let unavailable = TeamLineup(team: Team(id: -1, name: "—", code: "—"), formation: nil, players: [])

    var isAvailable: Bool { !players.isEmpty }
}

/// Provider-side match event (goal, card, substitution, VAR, …).
/// Rendered in the Timeline as official data, distinct from observations.
struct MatchEvent: Identifiable, Hashable {
    let id: Int
    let minute: Int?
    let type: EventType
    let teamSide: TeamSide?
    let primaryPlayerName: String?
    let detail: String?

    enum EventType: String, Hashable {
        case goal
        case cardYellow = "yellow_card"
        case cardRed = "red_card"
        case substitution
        case varDecision = "var"
        case periodStart = "period_start"
        case periodEnd = "period_end"
        case other
    }
}
