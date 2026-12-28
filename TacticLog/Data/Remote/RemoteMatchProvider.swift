import Foundation

/// Live `MatchProviding` implementation talking to the `football` Edge
/// Function through an injectable transport (mocked in tests, Supabase
/// Functions in production).
///
/// Design notes:
/// - Fixture detail, lineups and events all resolve through the cached
///   `fixtureDetail` operation: the provider embeds events and lineups in
///   the detail response, so one shared-cache call answers all three —
///   fewer quota units than three dedicated operations.
/// - Fixture discovery is date-based (see `matches`): one `fixtures?date=`
///   request per calendar day, cached server-side per normalized date.
/// - An anonymous session is guaranteed before the first call (the Edge
///   Function rejects callers without a session).
struct RemoteMatchProvider: MatchProviding {
    let transport: any FootballProxyTransport
    /// Ensures a Supabase session exists (anonymous is fine). Injected so
    /// the provider stays testable without an auth stack.
    let ensureSession: @Sendable () async -> Void

    init(
        transport: any FootballProxyTransport,
        ensureSession: @escaping @Sendable () async -> Void = {}
    ) {
        self.transport = transport
        self.ensureSession = ensureSession
    }

    // MARK: - MatchProviding

    /// Fixtures discovery is date-based, not league+season based.
    ///
    /// Live-verified against our subscription: `fixtures?date=YYYY-MM-DD`
    /// succeeds (returning every competition playing that day) while
    /// `fixtures?date=…&league=N` is rejected because the free plan makes
    /// `league` require a `season`, and the free plan only exposes archived
    /// seasons (2022–2024), never the current one. So we query by date and
    /// keep only the app's enabled competitions client-side, which works
    /// wherever the provider allows the date at all.
    ///
    /// The provider answers one day per request; a `[from, to]` range
    /// expands to one call per day (bounded by `maxDateWindowDays`). Days
    /// the plan rejects (outside the current window) fail individually and
    /// are skipped — only a wholly empty result rethrows, matching the
    /// previous partial-success-beats-failure behaviour. Each call carries
    /// only `{date}`, so the server cache key is normalized per day.
    func matches(competitionID: Int?, from: Date?, to: Date?) async throws -> [FootballMatch] {
        await ensureSession()

        // Day arithmetic happens in UTC: the proxy queries the provider
        // with `timezone=UTC`, so a `date` value selects a UTC calendar day.
        // A caller's local day (Matches tab) may span two UTC days in
        // non-UTC timezones, and both are queried, so no fixture in the
        // requested local day can be missed.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let startDate = calendar.startOfDay(for: from ?? Date())
        // No upper date means "that same day" (the Matches tab is a
        // single-day view); a supplied range is expanded day by day.
        let rawEnd = calendar.startOfDay(for: to ?? (from ?? Date()))
        let endDate = max(rawEnd, startDate)

        var days: [Date] = []
        var cursor = startDate
        while cursor <= endDate && days.count < Self.maxDateWindowDays {
            days.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        let allowedLeagues: Set<Int> =
            competitionID.map { [$0] } ?? Set(CompetitionConfig.enabled.map(\.providerLeagueID))

        var seen = Set<Int>()
        var collected: [FootballMatch] = []
        var lastError: (any Error)?
        for day in days {
            do {
                let data = try await transport.fetch(
                    operation: "fixtures",
                    params: ["date": Self.dayFormatter.string(from: day)]
                )
                for fixture in APIFootballMapper.mapFixtures(data)
                where allowedLeagues.contains(fixture.competition.id) && !seen.contains(fixture.id) {
                    seen.insert(fixture.id)
                    collected.append(fixture)
                }
            } catch {
                // Partial success beats total failure: one rejected day
                // (e.g. outside the plan's rolling window) must not blank
                // the whole tab. Only rethrow when every day failed.
                lastError = error
            }
        }
        if collected.isEmpty, let lastError { throw lastError }
        return collected.sorted { $0.kickoffDate < $1.kickoffDate }
    }

    func match(fixtureID: Int) async throws -> FootballMatch? {
        await ensureSession()
        let data = try await fetchDetail(fixtureID: fixtureID)
        return APIFootballMapper.mapFixtures(data).first
    }

    func lineups(fixtureID: Int) async throws -> MatchLineups? {
        await ensureSession()
        let detail = try await detailDTO(fixtureID: fixtureID)
        guard let homeID = detail?.teams?.home?.id, let awayID = detail?.teams?.away?.id,
              let lineups = detail?.lineups
        else { return nil }
        return APIFootballMapper.mapLineups(lineups, homeTeamID: homeID, awayTeamID: awayID)
    }

    func events(fixtureID: Int) async throws -> [MatchEvent] {
        await ensureSession()
        let detail = try await detailDTO(fixtureID: fixtureID)
        guard let homeID = detail?.teams?.home?.id, let awayID = detail?.teams?.away?.id,
              let events = detail?.events
        else { return [] }
        return APIFootballMapper.mapEvents(events, homeTeamID: homeID, awayTeamID: awayID)
    }

    // MARK: - Private

    private func fetchDetail(fixtureID: Int) async throws -> Data {
        try await transport.fetch(operation: "fixtureDetail", params: ["id": String(fixtureID)])
    }

    private func detailDTO(fixtureID: Int) async throws -> APIFootballFixtureDTO? {
        let data = try await fetchDetail(fixtureID: fixtureID)
        return (try? JSONDecoder().decode([APIFootballFixtureDTO].self, from: data))?
            .filter { $0.fixture?.id != nil }
            .first
    }

    /// Upper bound on the days expanded from a `[from, to]` range, so a
    /// stray wide range can never fan out into an unbounded burst of
    /// provider calls.
    static let maxDateWindowDays = 8

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
