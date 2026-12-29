import Foundation

/// Lineups for both sides of a fixture.
struct MatchLineups: Hashable {
    let home: TeamLineup
    let away: TeamLineup

    var isAvailable: Bool { home.isAvailable && away.isAvailable }
}

/// Boundary to the external football data source (API-Football primary with
/// a Highlightly fallback, both behind the Supabase Edge Function). The mock
/// implementation lets all UI work proceed without network access.
///
/// Fixture ids are only unique within one provider's id space, so any lookup
/// for a fixture discovered from another provider must carry that provider
/// (see `FootballMatch.provider`). The provider-less overloads default to
/// API-Football, the historical behavior.
protocol MatchProviding: Sendable {
    /// Fixtures kicking off on exactly one local calendar day, filtered to
    /// the optional competition (or, when nil, to the app's enabled
    /// competitions). Providers never fan out into ranges or neighboring
    /// days: one requested day answers one day.
    func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch]
    /// Day fetch carrying the response's completeness marker (see
    /// `MatchDayResult`); `matches` above is this result's fixture list.
    func matchesResult(competitionID: Int?, on day: Date) async throws -> MatchDayResult
    func match(fixtureID: Int) async throws -> FootballMatch?
    func lineups(fixtureID: Int) async throws -> MatchLineups?
    func events(fixtureID: Int) async throws -> [MatchEvent]

    /// Provider-pinned variants. The proxy answers a `matches` day query
    /// with API-Football first and falls back to Highlightly where eligible;
    /// the returned matches carry the provider that actually served them,
    /// and detail/lineup/events lookups for those fixtures must pin the
    /// same provider so the id resolves in the right id space.
    func matches(competitionID: Int?, on day: Date, provider: MatchDataProviderID) async throws -> [FootballMatch]
    /// Day fetch carrying the response's completeness marker; `matches`
    /// above is this result's fixture list.
    func matchesResult(competitionID: Int?, on day: Date, provider: MatchDataProviderID) async throws -> MatchDayResult
    func match(fixtureID: Int, provider: MatchDataProviderID) async throws -> FootballMatch?
    func lineups(fixtureID: Int, provider: MatchDataProviderID) async throws -> MatchLineups?
    func events(fixtureID: Int, provider: MatchDataProviderID) async throws -> [MatchEvent]

    /// The interval of dates this provider can answer, or `nil` when it has
    /// no known date restriction. The live provider reports the provider
    /// plan's rolling fixture window so the UI can show an explicit
    /// date-unavailable state instead of firing doomed requests. Consult
    /// `capabilities()` first: it reflects the live proxy's configured
    /// fallbacks (a wider interval when Highlightly is enabled).
    var supportedDateRange: DateInterval? { get }

    /// Live capabilities reported by the proxy (provider configuration and
    /// effective date coverage), or `nil` when unavailable. Cache-friendly:
    /// the Edge Function answers `status` from configuration alone.
    func capabilities() async -> ProviderCapabilities?
}

/// What the `football` proxy can currently serve, from its `status`
/// operation. `supportedDateRange` is the effective interval across all
/// configured providers; nil means "only the narrow primary window applies".
struct ProviderCapabilities: Sendable {
    let highlightlyConfigured: Bool
    let supportedDateRange: DateInterval?
}

extension MatchProviding {
    // Providers that only answer the classic API-Football-shaped queries
    // (the mock, and any future single-source implementation) satisfy the
    // pinned variants by ignoring the hint.
    func matches(competitionID: Int?, on day: Date, provider: MatchDataProviderID) async throws -> [FootballMatch] {
        try await matches(competitionID: competitionID, on: day)
    }

    /// Providers without a completeness marker answer complete days.
    func matchesResult(competitionID: Int?, on day: Date, provider: MatchDataProviderID) async throws -> MatchDayResult {
        MatchDayResult(matches: try await matches(competitionID: competitionID, on: day, provider: provider),
                       partial: false)
    }

    func matchesResult(competitionID: Int?, on day: Date) async throws -> MatchDayResult {
        MatchDayResult(matches: try await matches(competitionID: competitionID, on: day), partial: false)
    }

    func match(fixtureID: Int, provider: MatchDataProviderID) async throws -> FootballMatch? {
        try await match(fixtureID: fixtureID)
    }

    func lineups(fixtureID: Int, provider: MatchDataProviderID) async throws -> MatchLineups? {
        try await lineups(fixtureID: fixtureID)
    }

    func events(fixtureID: Int, provider: MatchDataProviderID) async throws -> [MatchEvent] {
        try await events(fixtureID: fixtureID)
    }

    var supportedDateRange: DateInterval? { nil }

    func capabilities() async -> ProviderCapabilities? { nil }
}

enum MatchProviderError: Error, Equatable {
    case rateLimited
    case unavailable
    /// The plan behind the provider only serves a limited rolling window of
    /// dates and the requested day sits outside it. This is a deterministic
    /// plan limitation, not a network failure: retrying the same date now
    /// would fail identically.
    case dateOutsideProviderWindow(detail: String?)
    /// The proxy's upstream data quota for the current day is spent and no
    /// cached answer exists. Distinct from `dateOutsideProviderWindow` (the
    /// date IS answerable, just not right now) and from a generic failure:
    /// the UI shows its own "daily limit" state, retrying later in the day
    /// rather than immediately.
    case quotaExhausted
}

/// One day's fixtures plus the provider's confidence in that answer.
/// `partial` means at least one competition could not be refreshed and is
/// shown from a stale copy (or was skipped) — the UI adds a notice instead
/// of implying full coverage.
struct MatchDayResult: Sendable {
    let matches: [FootballMatch]
    let partial: Bool
}
