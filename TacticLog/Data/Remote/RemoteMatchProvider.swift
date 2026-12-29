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
/// - Fixture discovery is single-day (see `matches`): exactly one
///   `fixtures?date=` request per selected calendar day, cached
///   server-side per (date, timezone) pair.
/// - An anonymous session is guaranteed before the first call (the Edge
///   Function rejects callers without a session).
struct RemoteMatchProvider: MatchProviding {
    let transport: any FootballProxyTransport
    /// Calendar timezone for day math and date parameters — the device zone
    /// in production, injected in tests. The proxy forwards its identifier
    /// to the provider, which live-verified interprets `date` in exactly
    /// that timezone, so one `date` query answers one calendar day here.
    let timeZone: TimeZone
    /// Clock for the plan-window computation — injected in tests so the
    /// rolling free-plan window is deterministic.
    let now: @Sendable () -> Date
    /// Ensures a Supabase session exists (anonymous is fine). Injected so
    /// the provider stays testable without an auth stack.
    let ensureSession: @Sendable () async -> Void

    init(
        transport: any FootballProxyTransport,
        timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() },
        ensureSession: @escaping @Sendable () async -> Void = {}
    ) {
        self.transport = transport
        self.timeZone = timeZone
        self.now = now
        self.ensureSession = ensureSession
    }

    // MARK: - Provider plan window

    /// Live-verified free-plan limitation: `fixtures?date=` is answered only
    /// for a rolling window of **today ±1 day** (outside it the provider
    /// rejects the query with "try from <d1> to <d2>"). Exposed so the
    /// Matches UI can state the limitation up front instead of burning a
    /// request on a day that cannot be answered.
    var supportedDateRange: DateInterval? {
        Self.freePlanDateRange(now: now(), timeZone: timeZone)
    }

    /// The free plan's rolling window as a `[today-1, today+2)` interval in
    /// `timeZone` — shared by the provider and the view model's checks.
    static func freePlanDateRange(now: Date, timeZone: TimeZone) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 2, to: today) ?? today
        return DateInterval(start: start, end: end)
    }

    // MARK: - MatchProviding

    /// Fixture discovery is exactly one `fixtures?date=` request for the
    /// selected local calendar day — never a range, never neighboring days.
    ///
    /// Live-verified against our subscription: `fixtures?date=YYYY-MM-DD`
    /// succeeds (returning every competition playing that day) while
    /// `fixtures?date=…&league=N` is rejected because the free plan makes
    /// `league` require a `season`, and the free plan only exposes archived
    /// seasons (2022–2024), never the current one. So we query by date and
    /// keep only the app's enabled competitions (203, 39, 2) client-side,
    /// which works wherever the provider allows the date at all.
    ///
    /// Timezone strategy: the day string is produced in `timeZone` and the
    /// same identifier is sent as `timezone`, so the provider answers the
    /// query with that calendar's day boundaries (live-verified). Results
    /// are still re-filtered to `[startOfDay, startOfDay+1)` in `timeZone`
    /// so a provider that answered in another calendar — or a stale cache
    /// entry — can never show Wednesday's fixtures under Tuesday. Each
    /// request carries only `{date, timezone}`, keeping the server cache
    /// key independent per (day, timezone) pair.
    ///
    /// Errors (including the free plan's out-of-window rejection, mapped to
    /// `.dateOutsideProviderWindow`) propagate untouched: one day, one
    /// answer, no silent day-substitution.
    func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
        await ensureSession()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: day)
        let windowEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart

        let data = try await transport.fetch(
            operation: "fixtures",
            params: [
                "date": dayFormatter.string(from: dayStart),
                "timezone": Self.providerTimezoneIdentifier(timeZone),
            ]
        )

        let allowedLeagues: Set<Int> =
            competitionID.map { [$0] } ?? Set(CompetitionConfig.enabled.map(\.providerLeagueID))
        return APIFootballMapper.mapFixtures(data)
            .filter { fixture in
                allowedLeagues.contains(fixture.competition.id)
                    && fixture.kickoffDate >= dayStart && fixture.kickoffDate < windowEnd
            }
            .sorted { $0.kickoffDate < $1.kickoffDate }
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

    /// Formats dates in this provider's calendar timezone: the `date`
    /// parameter must name a day in the same timezone `timezone` declares.
    private var dayFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    /// The identifier the provider accepts: a real IANA name when the zone
    /// has one, otherwise a "+HH:mm" offset (fixed GMT zones, or devices on
    /// machines without an IANA zone) — mirrors the proxy's allow-list.
    static func providerTimezoneIdentifier(_ timeZone: TimeZone) -> String {
        if timeZone.identifier.contains("/") { return timeZone.identifier }
        let seconds = timeZone.secondsFromGMT()
        if seconds == 0 { return "UTC" }
        let sign = seconds < 0 ? "-" : "+"
        let magnitude = abs(seconds)
        return String(format: "%@%02d:%02d", sign, magnitude / 3600, (magnitude % 3600) / 60)
    }

    /// Day string for `date` in an arbitrary zone (matches' parameter and
    /// test assertions of what day a `Date` resolves to).
    static func dayString(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
