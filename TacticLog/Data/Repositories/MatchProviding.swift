import Foundation

/// Lineups for both sides of a fixture.
struct MatchLineups: Hashable {
    let home: TeamLineup
    let away: TeamLineup

    var isAvailable: Bool { home.isAvailable && away.isAvailable }
}

/// Boundary to the external football data source (API-Football via
/// Supabase Edge Functions in Milestone 2). The mock implementation lets
/// all UI work proceed without network access.
protocol MatchProviding: Sendable {
    /// Fixtures for an optional competition filter around the given dates.
    func matches(competitionID: Int?, from: Date?, to: Date?) async throws -> [FootballMatch]
    func match(fixtureID: Int) async throws -> FootballMatch?
    func lineups(fixtureID: Int) async throws -> MatchLineups?
    func events(fixtureID: Int) async throws -> [MatchEvent]
}

enum MatchProviderError: Error {
    case rateLimited
    case unavailable
}
