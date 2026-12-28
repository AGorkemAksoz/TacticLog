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
/// - `matches(competitionID:)` with no competition fans out to the enabled
///   leagues from `CompetitionConfig`; each league request is cached
///   independently server-side.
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

    func matches(competitionID: Int?, from: Date?, to: Date?) async throws -> [FootballMatch] {
        await ensureSession()

        let ids: [Int]
        if let competitionID {
            ids = [competitionID]
        } else {
            ids = CompetitionConfig.enabled.map(\.providerLeagueID)
        }

        var params: [String: String] = [:]
        let formatter = Self.dayFormatter
        let now = Date()
        let fromDate = from ?? now
        let toDate = to ?? Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: CompetitionConfig.defaultHorizonDays, to: now) ?? now
        params["from"] = formatter.string(from: fromDate)
        params["to"] = formatter.string(from: max(toDate, fromDate))

        var seen = Set<Int>()
        var collected: [FootballMatch] = []
        var lastError: (any Error)?
        for id in ids {
            params["league"] = String(id)
            params["season"] = String(CompetitionConfig.seasonYear(for: fromDate))
            do {
                let data = try await transport.fetch(operation: "fixtures", params: params)
                for fixture in APIFootballMapper.mapFixtures(data) where !seen.contains(fixture.id) {
                    seen.insert(fixture.id)
                    collected.append(fixture)
                }
            } catch {
                // Partial success beats total failure: one league failing
                // (e.g. season not yet started upstream) must not blank the
                // whole tab. Only rethrow when every league failed.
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

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
