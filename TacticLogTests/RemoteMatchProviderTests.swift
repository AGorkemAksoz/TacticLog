import Testing
import Foundation
import Supabase
@testable import TacticLog

// MARK: - Test doubles

/// Scripted transport: responses keyed by "operation", "operation:league"
/// or "operation:date", every call recorded for assertions.
private actor FakeTransport: FootballProxyTransport {
    var responses: [String: Result<Data, any Error>] = [:]
    var calls: [(operation: String, params: [String: String])] = []

    func respond(_ data: String, for key: String) {
        responses[key] = .success(Data(data.utf8))
    }

    func fail(with error: any Error, for key: String = "*") {
        responses[key] = .failure(error)
    }

    func fetch(operation: String, params: [String: String]) async throws -> Data {
        let key = params["league"].map { "\(operation):\($0)" }
            ?? params["date"].map { "\(operation):\($0)" }
            ?? operation
        calls.append((operation, params))
        guard let result = responses[key] ?? responses[operation] ?? responses["*"] else {
            throw MatchProviderError.unavailable
        }
        return try result.get()
    }
}

// MARK: - Provider payloads (verified v3 shapes, trimmed to mapped fields)

private let fixtureListJSON = """
[
  {
    "fixture": { "id": 111, "status": { "short": "NS", "long": "Not Started", "elapsed": null, "extra": null },
                 "date": "2027-01-02T19:00:00+00:00", "venue": { "name": "Anfield", "city": "Liverpool" } },
    "league": { "id": 39, "name": "Premier League", "country": "England", "season": 2026 },
    "teams": { "home": { "id": 40, "name": "Liverpool", "logo": "https://media.api-sports.io/football/teams/40.png" },
               "away": { "id": 49, "name": "Chelsea" } },
    "goals": { "home": null, "away": null },
    "score": { "halftime": null, "fulltime": null }
  },
  {
    "fixture": { "id": 222, "status": { "short": "2H", "long": "Second Half", "elapsed": 67, "extra": 3 },
                 "date": "2026-12-28T17:00:00+00:00" },
    "league": { "id": 203, "name": "Süper Lig", "country": "Türkiye", "season": 2026 },
    "teams": { "home": { "id": 665, "name": "Galatasaray" }, "away": { "id": 663, "name": "Fenerbahçe" } },
    "goals": { "home": 2, "away": 1 },
    "score": { "halftime": { "home": 1, "away": 1 }, "fulltime": null }
  }
]
"""

private func detailJSON(includeLineups: Bool = true, includeEvents: Bool = true) -> String {
    let lineups = includeLineups ? """
    , "lineups": [
      { "team": { "id": 40, "name": "Liverpool" }, "formation": "4-3-3",
        "startXI": [
          { "player": { "id": 1, "name": "Alisson", "position": "G", "number": 1 } },
          { "player": { "id": 2, "name": "Van Dijk", "position": "D", "number": 4 } },
          { "player": { "id": 3, "name": "Midorfield", "position": "", "number": 38 } }
        ],
        "substitutes": [ { "player": { "id": 99, "name": "Sub", "position": "F", "number": 18 } } ] },
      { "team": { "id": 49, "name": "Chelsea" }, "formation": "3-1-4-2",
        "startXI": [ { "player": { "id": 4, "name": "Sanchez", "position": "G" } } ] }
    ]
    """ : ""
    let events = includeEvents ? """
    , "events": [
      { "time": { "elapsed": 23, "extra": null }, "team": { "id": 40, "name": "Liverpool" },
        "player": { "id": 10, "name": "Salah", "type": "Goal" }, "type": "Goal", "detail": "Normal Goal" },
      { "time": { "elapsed": 55, "extra": null }, "team": { "id": 49, "name": "Chelsea" },
        "player": { "id": 11, "name": "Enzo", "type": "Card" }, "type": "Card", "detail": "Yellow Card" },
      { "time": { "elapsed": 90, "extra": 4 }, "team": { "id": 40, "name": "Liverpool" },
        "player": { "id": 12, "name": "Nunez", "type": "Goal" }, "type": "Goal", "detail": "Normal Goal" },
      { "time": { "elapsed": 71, "extra": null }, "team": { "id": 49 },
        "player": null, "type": "Mystery", "detail": "Something new" }
    ]
    """ : ""
    return """
    [{
      "fixture": { "id": 111, "status": { "short": "FT", "long": "Match Finished", "elapsed": 90, "extra": null },
                   "date": "2026-12-20T19:00:00+00:00", "venue": { "name": "Anfield" } },
      "league": { "id": 39, "name": "Premier League", "country": "England", "season": 2026 },
      "teams": { "home": { "id": 40, "name": "Liverpool" }, "away": { "id": 49, "name": "Chelsea" } },
      "goals": { "home": 2, "away": 1 },
      "score": { "halftime": { "home": 0, "away": 1 }, "fulltime": { "home": 2, "away": 1 } }
      \(lineups)\(events)
    }]
    """
}

private func providerDate(_ text: String) -> String {
    "[{ \"fixture\": { \"id\": 5, \"status\": { \"short\": \"NS\" }, \"date\": \"\(text)\" }," +
    " \"league\": { \"id\": 39, \"name\": \"PL\", \"country\": \"England\" }," +
    " \"teams\": { \"home\": { \"id\": 1, \"name\": \"A\" }, \"away\": { \"id\": 2, \"name\": \"B\" } } }]"
}

// MARK: - Fixture mapping

struct RemoteFixtureMappingTests {
    @Test("Fixture list maps to domain matches with status, score and venue")
    func fixtureList() throws {
        let matches = APIFootballMapper.mapFixtures(Data(fixtureListJSON.utf8))
        #expect(matches.count == 2)

        let upcoming = matches[0]
        #expect(upcoming.providerFixtureId == 111)
        #expect(upcoming.status == .scheduled)
        #expect(upcoming.score == nil, "null pre-match goals must stay nil, not 0-0")
        #expect(upcoming.venue == "Anfield")
        #expect(upcoming.homeTeam.code == "LIV")
        #expect(upcoming.awayTeam.name == "Chelsea")
        #expect(upcoming.competition.id == 39)
        #expect(upcoming.kickoffDate < Date(timeIntervalSince1970: 2_000_000_000))

        let live = matches[1]
        #expect(live.status == .live(minute: 67, elapsed: 70), "stoppage time folded into elapsed")
        #expect(live.score?.display == "2 - 1")
        #expect(live.competition.country == "Türkiye")
        #expect(live.venue == nil, "missing venue stays nil")
    }

    @Test("Status short codes map across the documented set, unknowns to scheduled")
    func statuses() {
        func status(_ short: String, elapsed: Int? = nil) -> MatchStatus {
            APIFootballMapper.mapStatus(
                .init(short: .some(short), long: nil, elapsed: elapsed, extra: nil)
            )
        }
        #expect(status("NS") == .scheduled)
        #expect(status("TBD") == .scheduled)
        #expect(status("1H", elapsed: 12) == .live(minute: 12, elapsed: 12))
        #expect(status("HT", elapsed: 45) == .halftime)
        #expect(status("FIN") == .finished)
        #expect(status("PST") == .postponed)
        #expect(status("CANC") == .cancelled)
        #expect(status("QUANTUM_LEAP") == .scheduled, "unknown codes degrade to scheduled")
        #expect(APIFootballMapper.mapStatus(nil) == .scheduled)
    }

    @Test("Finished fixtures prefer fulltime score; malformed dates drop the fixture")
    func scoresAndDates() {
        let detail = APIFootballMapper.mapFixtures(Data(detailJSON().utf8))
        #expect(detail.first?.score == MatchScore(home: 2, away: 1))

        #expect(APIFootballMapper.mapFixtures(Data(providerDate("garbage").utf8)).isEmpty)
        #expect(APIFootballMapper.mapFixtures(Data("not json".utf8)).isEmpty)
        #expect(APIFootballMapper.mapFixtures(Data("[]".utf8)).isEmpty)
    }

    @Test("Event types map to the domain set, unknown types to other, sides resolve")
    func events() {
        let detail = APIFootballMapper.mapFixtures(Data(detailJSON().utf8))
        #expect(detail.count == 1)

        let events = APIFootballMapper.mapEvents(
            Data(detailEventsJSON.utf8), homeTeamID: 40, awayTeamID: 49
        )
        #expect(events.count == 4)
        #expect(events[0] == MatchEvent(id: 0, minute: 23, type: .goal, teamSide: .home,
                                        primaryPlayerName: "Salah", detail: "Normal Goal"))
        #expect(events[1].type == .cardYellow)
        #expect(events[1].teamSide == .away)
        #expect(events[2].minute == 94, "90+4 folds extra time into the minute")
        #expect(events[3].type == .other, "unknown provider event type stays visible as other")
        #expect(events[3].teamSide == .away)
    }

    @Test("Red cards and VAR map by detail discriminator")
    func eventDetails() {
        #expect(APIFootballMapper.mapEventType(type: "Card", detail: "Second Yellow Card") == .cardYellow)
        #expect(APIFootballMapper.mapEventType(type: "Card", detail: "Red Card") == .cardRed)
        #expect(APIFootballMapper.mapEventType(type: "Var", detail: "Goal cancelled") == .varDecision)
        #expect(APIFootballMapper.mapEventType(type: "Subst", detail: nil) == .substitution)
        #expect(APIFootballMapper.mapEventType(type: nil, detail: nil) == .other)
        #expect(APIFootballMapper.mapEventType(type: "Card", detail: nil) == .other)
    }

    @Test("Lineups map with formation, positions and side resolution")
    func lineups() throws {
        let lineups = try #require(
            APIFootballMapper.mapLineups(Data(detailLineupsJSON.utf8), homeTeamID: 40, awayTeamID: 49)
        )
        #expect(lineups.home.formation?.lines == [4, 3, 3])
        #expect(lineups.home.players.map(\.name) == ["Alisson", "Van Dijk", "Midorfield"])
        #expect(lineups.home.players[0].position == .goalkeeper)
        #expect(lineups.home.players[1].shirtNumber == 4)
        #expect(lineups.home.players[2].position == .midfielder, "blank positions default to midfielder")
        #expect(lineups.away.formation == nil, "unlisted formation strings stay nil")
        #expect(!lineups.home.isConfirmed, "fewer than eleven players is not a confirmed lineup")
    }

    @Test("Missing lineups payload is absent data, not an error")
    func missingLineups() {
        #expect(APIFootballMapper.mapLineups(Data("[]".utf8), homeTeamID: 40, awayTeamID: 49) == nil)
        #expect(APIFootballMapper.mapLineups(Data("".utf8), homeTeamID: 1, awayTeamID: 2) == nil)
    }
}

private let detailEventsJSON: String = {
    // events block extracted from the detail fixture above
    detailJSON().eventsBlock
}()

private let detailLineupsJSON: String = {
    detailJSON().lineupsBlock
}()

extension String {
    /// Small extraction helper for the embedded blocks in `detailJSON()`.
    var eventsBlock: String { block(named: "events") }
    var lineupsBlock: String { block(named: "lineups") }

    private func block(named: String) -> String {
        guard let range = range(of: "\"\(named)\": [") else { return "[]" }
        // The match ends on the opening bracket, so count it as depth 1.
        var depth = 1
        let open = index(before: range.upperBound)
        var cursor = range.upperBound
        while cursor < endIndex {
            let ch = self[cursor]
            if ch == "[" { depth += 1 }
            if ch == "]" {
                depth -= 1
                if depth == 0 {
                    return String(self[open...cursor])
                }
            }
            cursor = index(after: cursor)
        }
        return "[]"
    }
}

// MARK: - Provider behaviour through a fake transport

struct RemoteMatchProviderTests {
    /// Fixtures from every relevant shape for discovery tests: the three
    /// enabled competitions, an unsupported league (must be dropped) and a
    /// fixture with no competition metadata at all (also dropped).
    private static let discoveryJSON = """
    [
      { "fixture": { "id": 301, "status": { "short": "NS" }, "date": "2026-12-28T19:00:00+00:00" },
        "league": { "id": 135, "name": "Bundesliga", "country": "Germany" },
        "teams": { "home": { "id": 1, "name": "Unsup Home" }, "away": { "id": 2, "name": "Unsup Away" } } },
      { "fixture": { "id": 302, "status": { "short": "2H", "elapsed": 55 }, "date": "2026-12-28T17:00:00+00:00" },
        "league": { "id": 39, "name": "Premier League", "country": "England" },
        "teams": { "home": { "id": 3, "name": "PL Home" }, "away": { "id": 4, "name": "PL Away" } },
        "goals": { "home": 1, "away": 0 } },
      { "fixture": { "id": 303, "status": { "short": "FT" }, "date": "2026-12-28T15:00:00+00:00" },
        "league": { "id": 203, "name": "Süper Lig", "country": "Türkiye" },
        "teams": { "home": { "id": 5, "name": "SL Home" }, "away": { "id": 6, "name": "SL Away" } },
        "goals": { "home": 2, "away": 2 } },
      { "fixture": { "id": 304, "status": { "short": "FT" }, "date": "2026-12-28T14:00:00+00:00" },
        "teams": { "home": { "id": 7, "name": "No League Home" }, "away": { "id": 8, "name": "No League Away" } },
        "goals": { "home": 1, "away": 1 } },
      { "fixture": { "id": 305, "status": { "short": "NS" }, "date": "2026-12-28T20:00:00+00:00" },
        "league": { "id": 2, "name": "Champions League", "country": "Europe" },
        "teams": { "home": { "id": 9, "name": "UCL Home" }, "away": { "id": 10, "name": "UCL Away" } } }
    ]
    """

    private func utcDay(_ offsetDays: Int = 0) -> String {
        let day = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: offsetDays, to: .now) ?? .now
        return RemoteMatchProvider.dayFormatter.string(from: day)
    }

    private func utcDate(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: text)
    }

    @Test("date queries carry only the normalized date param — no league, season or from/to")
    func dateOnlyParams() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)

        _ = try await provider.matches(
            competitionID: 203,
            from: utcDate("\(utcDay()) 00:00"),
            to: utcDate("\(utcDay(1)) 23:00")
        )

        let calls = await transport.calls
        #expect(calls.count == 2, "one date call per calendar day in the range")
        #expect(calls.map { $0.params["date"] ?? "" } == [utcDay(0), utcDay(1)])
        for call in calls {
            #expect(call.operation == "fixtures")
            #expect(call.params.count == 1, "date-only query keeps the server cache key normalized per day")
            #expect(call.params["league"] == nil && call.params["season"] == nil
                    && call.params["from"] == nil && call.params["to"] == nil,
                    "free plan rejects league without season and from/to ranges")
        }
    }

    @Test("no dates given queries just today")
    func defaultsToToday() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)
        let matches = try await provider.matches(competitionID: nil, from: nil, to: nil)

        let calls = await transport.calls
        #expect(calls.count == 1)
        #expect(calls[0].params["date"] == utcDay())
        #expect(!matches.isEmpty)
    }

    @Test("date results are filtered to the enabled competitions; explicit filter narrows further")
    func competitionFiltering() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)

        let all = try await provider.matches(competitionID: nil, from: nil, to: nil)
        #expect(Set(all.map(\.competition.id)) == [39, 203, 2],
                "unsupported league 135 and the league-less fixture never surface")
        #expect(all.map(\.providerFixtureId) == [303, 302, 305], "sorted by kickoff")

        let plOnly = try await provider.matches(competitionID: 39, from: nil, to: nil)
        #expect(plOnly.map(\.providerFixtureId) == [302])
    }

    @Test("missing competition metadata drops the fixture, never a fake row")
    func missingCompetitionMetadata() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)
        let matches = try await provider.matches(competitionID: nil, from: nil, to: nil)
        #expect(!matches.contains { $0.providerFixtureId == 304 },
                "fixture without league.id cannot belong to a supported competition")
    }

    @Test("empty match day is a valid empty result, not an error")
    func emptyMatchDay() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)
        let matches = try await provider.matches(competitionID: nil, from: nil, to: nil)
        #expect(matches.isEmpty)
    }

    @Test("duplicate fixtures across day queries are deduped")
    func dedupeAcrossDays() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)
        let matches = try await provider.matches(
            competitionID: nil,
            from: utcDate("\(utcDay()) 12:00"),
            to: utcDate("\(utcDay(1)) 12:00")
        )
        #expect(matches.map(\.providerFixtureId) == [303, 302, 305], "second identical day adds nothing")
    }

    @Test("one failing day does not blank the tab; all failing days rethrow")
    func partialFailure() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures:\(utcDay(1))")
        await transport.fail(with: MatchProviderError.unavailable, for: "fixtures:\(utcDay(0))")
        let provider = RemoteMatchProvider(transport: transport)

        let matches = try await provider.matches(
            competitionID: nil,
            from: utcDate("\(utcDay()) 12:00"),
            to: utcDate("\(utcDay(1)) 12:00")
        )
        #expect(matches.count == 3, "partial success wins")

        let failing = FakeTransport()
        await failing.fail(with: MatchProviderError.rateLimited)
        await #expect(throws: MatchProviderError.self) {
            _ = try await RemoteMatchProvider(transport: failing)
                .matches(competitionID: nil, from: nil, to: nil)
        }
    }

    @Test("provider quota exhaustion surfaces as a typed error, not a crash")
    func quotaError() async throws {
        let transport = FakeTransport()
        await transport.fail(with: MatchProviderError.unavailable) // quota_exhausted maps here
        let provider = RemoteMatchProvider(transport: transport)
        do {
            _ = try await provider.matches(competitionID: nil, from: nil, to: nil)
            Issue.record("expected a typed provider error")
        } catch let error as MatchProviderError {
            if case .unavailable = error { } else {
                Issue.record("expected .unavailable, got \(error)")
            }
        }
    }

    @Test("wide date ranges are clamped so discovery cannot burst the quota")
    func rangeClamped() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport)
        _ = try? await provider.matches(
            competitionID: nil,
            from: utcDate("\(utcDay()) 00:00"),
            to: utcDate("\(utcDay(30)) 00:00")
        )
        let calls = await transport.calls
        #expect(calls.count == RemoteMatchProvider.maxDateWindowDays)
    }

    @Test("Fixture detail answers match, lineups and events with side context")
    func detailReuse() async throws {
        let transport = FakeTransport()
        await transport.respond(detailJSON(), for: "fixtureDetail")
        let provider = RemoteMatchProvider(transport: transport)

        let match = try await provider.match(fixtureID: 111)
        #expect(match?.providerFixtureId == 111)
        #expect(match?.score == MatchScore(home: 2, away: 1))

        let lineups = try await provider.lineups(fixtureID: 111)
        #expect(lineups?.home.team.name == "Liverpool")
        #expect(lineups?.home.formation?.lines == [4, 3, 3])

        let events = try await provider.events(fixtureID: 111)
        #expect(events.count == 4)
        #expect(events.first?.teamSide == .home)

        let calls = await transport.calls
        #expect(calls.count == 3)
        #expect(Set(calls.map(\.operation)) == ["fixtureDetail"], "detail response embeds everything")
    }

    @Test("Absent lineups and events are nil/empty, not errors")
    func absentBlocks() async throws {
        let transport = FakeTransport()
        await transport.respond(detailJSON(includeLineups: false, includeEvents: false), for: "fixtureDetail")
        let provider = RemoteMatchProvider(transport: transport)

        let lineups = try await provider.lineups(fixtureID: 111)
        #expect(lineups == nil)
        let events = try await provider.events(fixtureID: 111)
        #expect(events.isEmpty)
        #expect(try await provider.match(fixtureID: 111) != nil)
    }

    @Test("Unknown fixture (empty provider array) maps to nil / []")
    func unknownFixture() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtureDetail")
        let provider = RemoteMatchProvider(transport: transport)
        #expect(try await provider.match(fixtureID: 999) == nil)
        #expect(try await provider.lineups(fixtureID: 999) == nil)
        #expect(try await provider.events(fixtureID: 999) == [])
    }

    @Test("Transport failures propagate to the caller")
    func transportFailure() async throws {
        let transport = FakeTransport()
        await transport.fail(with: MatchProviderError.rateLimited)
        let provider = RemoteMatchProvider(transport: transport)
        await #expect(throws: MatchProviderError.self) {
            _ = try await provider.match(fixtureID: 111)
        }
    }

    @Test("Session guarantee runs before the first provider call")
    func sessionGate() async throws {
        actor Gate {
            private(set) var hits = 0
            func bump() { hits += 1 }
        }
        let gate = Gate()
        let transport = FakeTransport()
        await transport.respond(fixtureListJSON, for: "fixtures")
        let provider = RemoteMatchProvider(transport: transport) { await gate.bump() }
        _ = try await provider.matches(competitionID: 39, from: nil, to: nil)
        #expect(await gate.hits == 1)
    }
}

// MARK: - Error envelope mapping

struct ProxyErrorMappingTests {
    @Test("Normalized proxy codes map onto MatchProviderError")
    func mapping() throws {
        #expect(ProxyErrorMapper.map(code: "rate_limited", message: nil) == .rateLimited)
        #expect(ProxyErrorMapper.map(code: "quota_exhausted", message: nil) == .unavailable)
        #expect(ProxyErrorMapper.map(code: "provider_error", message: nil) == .unavailable)
        #expect(ProxyErrorMapper.map(code: "unauthorized", message: nil) == .unavailable)
        #expect(ProxyErrorMapper.map(code: "anything-else", message: nil) == .unavailable)
    }

    @Test("Edge Function error body decodes and classifies through the transport")
    func classification() throws {
        let body = Data("""
        { "error": { "code": "quota_exhausted", "message": "daily quota", "retryable": true, "retryAfterSeconds": 900 } }
        """.utf8)
        let envelope = try JSONDecoder().decode(ProxyErrorEnvelope.self, from: body)
        #expect(envelope.error.code == "quota_exhausted")
        #expect(envelope.error.retryAfterSeconds == 900)

        let classified = SupabaseFootballProxyTransport.classify(
            FunctionsError.httpError(code: 503, data: body)
        )
        #expect(classified == .unavailable)

        let limited = Data(#"{ "error": { "code": "rate_limited", "retryable": true } }"#.utf8)
        #expect(
            SupabaseFootballProxyTransport.classify(FunctionsError.httpError(code: 429, data: limited))
                == .rateLimited
        )
        // Non-envelope failures (network, decode) stay unavailable.
        #expect(SupabaseFootballProxyTransport.classify(URLError(.timedOut)) == .unavailable)
    }
}

// MARK: - Competition configuration

struct CompetitionConfigTests {
    @Test("MVP competitions carry the provider-verified league ids")
    func ids() {
        #expect(CompetitionConfig.entry(forID: 203)?.name == "Süper Lig")
        #expect(CompetitionConfig.entry(forID: 39)?.name == "Premier League")
        #expect(CompetitionConfig.entry(forID: 2)?.name == "Champions League")
        #expect(CompetitionConfig.enabled.count == 3)
    }

    @Test("Season year follows the European calendar convention")
    func season() {
        func date(_ iso: String) -> Date {
            ISO8601DateFormatter().date(from: iso) ?? Date(timeIntervalSince1970: 0)
        }
        #expect(CompetitionConfig.seasonYear(for: date("2026-12-28T00:00:00Z")) == 2026)
        #expect(CompetitionConfig.seasonYear(for: date("2026-08-01T00:00:00Z")) == 2026)
        #expect(CompetitionConfig.seasonYear(for: date("2027-02-15T00:00:00Z")) == 2026,
                "February belongs to the season that started the previous summer")
    }
}
