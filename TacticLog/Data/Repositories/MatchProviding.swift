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
    /// Fixtures kicking off on exactly one local calendar day, filtered to
    /// the optional competition (or, when nil, to the app's enabled
    /// competitions). Providers never fan out into ranges or neighboring
    /// days: one requested day answers one day.
    func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch]
    func match(fixtureID: Int) async throws -> FootballMatch?
    func lineups(fixtureID: Int) async throws -> MatchLineups?
    func events(fixtureID: Int) async throws -> [MatchEvent]

    /// The interval of dates this provider can answer, or `nil` when it has
    /// no known date restriction. The live provider reports the provider
    /// plan's rolling fixture window so the UI can show an explicit
    /// date-unavailable state instead of firing doomed requests.
    var supportedDateRange: DateInterval? { get }
}

extension MatchProviding {
    var supportedDateRange: DateInterval? { nil }
}

enum MatchProviderError: Error, Equatable {
    case rateLimited
    case unavailable
    /// The plan behind the provider only serves a limited rolling window of
    /// dates and the requested day sits outside it. This is a deterministic
    /// plan limitation, not a network failure: retrying the same date now
    /// would fail identically.
    case dateOutsideProviderWindow(detail: String?)
}
