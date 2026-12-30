import Testing
import Foundation
import Supabase
@testable import TacticLog

// MARK: - Test doubles

/// Scripted transport: responses keyed by "operation", "operation:league"
/// or "operation:date", every call recorded for assertions.
private actor FakeTransport: FootballProxyTransport {
    var responses: [String: Result<ProxyResponse, any Error>] = [:]
    var calls: [(operation: String, params: [String: String])] = []

    func respond(
        _ data: String, for key: String = "*",
        provider: MatchDataProviderID = .apiFootball, partial: Bool = false
    ) {
        responses[key] = .success(
            ProxyResponse(data: Data(data.utf8), provider: provider, partial: partial))
    }

    func fail(with error: any Error, for key: String = "*") {
        responses[key] = .failure(error)
    }

    func fetch(operation: String, params: [String: String]) async throws -> ProxyResponse {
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
    @Test("Every provider status short lands on a real MatchStatus")
    func everyStatusShortMaps() {
        // An unmapped short silently becomes .scheduled: a postponed or
        // abandoned game would show as upcoming and invite the user to a
        // match that never kicks off. Documented API-Football v3 codes
        // must map: PST (postponed) was observed in the saved 2026-12-29
        // fixture payload, and AWD (technical loss) is a finished result.
        // Undocumented aliases (PSTP, AWO) stay only as unverified
        // insurance; the proxy's own labels (POSTP, ABD, CANC, LIVE…)
        // must map because the app consumes them too.
        func map(_ short: String, elapsed: Int? = nil, extra: Int? = nil) -> MatchStatus {
            APIFootballMapper.mapStatus(
                .init(short: short, long: nil, elapsed: elapsed, extra: extra))
        }
        let live: [String] = ["1H", "2H", "LIVE", "ET", "BT", "INT", "SUSP", "P"]
        for short in live {
            if case .live = map(short, elapsed: 63) { continue }
            Issue.record("\(short) must classify as live, got \(map(short, elapsed: 63))")
        }
        #expect(map("HT") == .halftime)
        #expect(map("AWD") == .finished, "AWD is the documented technical-loss result")
        for short in ["FT", "FIN", "AET", "PEN", "WO", "AOT", "AWO"] {
            #expect(map(short) == .finished, "\(short) is a finished result (AWO: unverified alias)")
        }
        #expect(map("PST") == .postponed, "PST is the documented postponed code, seen in live payloads")
        for short in ["PSTP", "POSTP", "ANC"] {
            #expect(map(short) == .postponed, "\(short) is postponed (PSTP/ANC: unverified aliases, POSTP: our proxy)")
        }
        for short in ["ABD", "ABAN", "ABN"] {
            #expect(map(short) == .abandoned, "\(short) is abandoned")
        }
        #expect(map("CANC") == .cancelled)
        // Pre-match and unknown codes keep the scheduled fallback.
        for short in ["NS", "NST", "TBD", "MYSTERY"] {
            #expect(map(short) == .scheduled)
        }
        // Stoppage time folds into the display minute, never the sort key.
        #expect(map("2H", elapsed: 90, extra: 3) == .live(minute: 90, elapsed: 93))
    }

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

    @Test("Shootout, suspension and interruption are live; abandonment is its own state")
    func statusFamilies() {
        func status(_ short: String, elapsed: Int? = nil) -> MatchStatus {
            APIFootballMapper.mapStatus(
                .init(short: .some(short), long: nil, elapsed: elapsed, extra: nil)
            )
        }
        // "P" is an in-progress penalty shootout, not a pre-match state.
        #expect(status("P", elapsed: 120).isLive, "penalty shootout keeps the match live")
        // SUSP/INT fixtures are unfinished and may resume with scores kept.
        #expect(status("SUSP", elapsed: 60).isLive)
        #expect(status("INT", elapsed: 30).isLive)
        // Abandoned ≠ postponed: the game started and will not be replayed.
        #expect(status("ABD") == .abandoned)
        #expect(status("ABAN") == .abandoned)
        // "PEN" as a FINAL status (match decided on penalties) is finished.
        #expect(status("PEN", elapsed: 120) == .finished)
        #expect(status("AOT") == .finished, "match decided in extra time")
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
        #expect(events[2].minute == 90, "elapsed stays the base minute")
        #expect(events[2].addedTime == 4, "stoppage is kept separate and rendered 90+4")
        #expect(events[2].minuteLabel == "90+4")
        #expect(events[3].type == .other, "unknown provider event type stays visible as other")
        #expect(events[3].teamSide == .away)
    }

    @Test("AF-native event fields map: stoppage, assists, penalty kinds, substitution in/out")
    func afNativeEvents() {
        // Exact fields from the captured live fixture 1557546 detail: goals
        // carry `assist`; substitutions put the OUT (starter) player in
        // `player` and the IN (bench) player in `assist` on BOTH providers;
        // `detail` distinguishes penalty and own-goal variants. Stoppage
        // arrives as time.extra on 90+ events.
        let json = """
        [
          { "time": {"elapsed": 90, "extra": 3}, "team": {"id": 47}, "type": "Goal", "detail": "Penalty",
            "player": {"id": 1, "name": "Kane"}, "assist": {"id": null, "name": null} },
          { "time": {"elapsed": 4, "extra": null}, "team": {"id": 47}, "type": "Goal", "detail": "Normal Goal",
            "player": {"id": 2, "name": "Omar Marmoush"}, "assist": {"id": 3, "name": "M. Tel"} },
          { "time": {"elapsed": 33, "extra": null}, "team": {"id": 47}, "type": "Goal", "detail": "Own Goal",
            "player": {"id": 4, "name": "Van Dijk"}, "assist": null },
          { "time": {"elapsed": 55, "extra": null}, "team": {"id": 47}, "type": "Goal", "detail": "Missed Penalty",
            "player": {"id": 5, "name": "Haaland"}, "assist": null },
          { "time": {"elapsed": 45, "extra": null}, "team": {"id": 47}, "type": "subst", "detail": "Substitution 1",
            "player": {"id": 67972, "name": "Conor Gallagher"}, "assist": {"id": 863, "name": "Rodrigo Bentancur"} }
        ]
        """
        let events = APIFootballMapper.mapEvents(Data(json.utf8), homeTeamID: 47, awayTeamID: 51)
        #expect(events.count == 5)
        #expect(events[0].minute == 90 && events[0].addedTime == 3)
        #expect(events[0].type == .penalty)
        #expect(events[1].assistName == "M. Tel")
        #expect(events[2].type == .ownGoal)
        #expect(events[3].type == .missedPenalty, "a missed penalty must never render as a goal")
        #expect(events[4].type == .substitution)
        #expect(events[4].outPlayerName == "Conor Gallagher", "AF puts the OUT starter in `player` (real 1557546 row)")
        #expect(events[4].inPlayerName == "Rodrigo Bentancur", "AF puts the IN bench player in `assist`")
    }

    @Test("HL-normalized penalty and own-goal details map to the same kinds")
    func hlNormalizedGoalDetails() {
        #expect(APIFootballMapper.mapEventType(type: "Goal", detail: "Regular Goal") == .goal)
        #expect(APIFootballMapper.mapEventType(type: "Goal", detail: "Normal Goal") == .goal)
        #expect(APIFootballMapper.mapEventType(type: "Goal", detail: "Penalty") == .penalty)
        #expect(APIFootballMapper.mapEventType(type: "Goal", detail: "Penalty Missed") == .missedPenalty)
        #expect(APIFootballMapper.mapEventType(type: "Goal", detail: "Own Goal") == .ownGoal)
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
        #expect(lineups.away.formation?.rawLabel == "3-1-4-2")
        #expect(lineups.away.formation?.lines == [3, 1, 4, 2], "templates outside the board presets still parse")
        #expect(!lineups.home.isConfirmed, "fewer than eleven players is not a confirmed lineup")
        #expect(lineups.home.substitutes.map(\.name) == ["Sub"], "bench players are carried, not dropped")
    }

    @Test("Real API-Football payloads use pos + grid inside the player object")
    func afNativeLineupShape() throws {
        // Exact shape captured from the live API-Football fixture 1557546
        // detail response: `pos`/`grid` instead of `position`, grid null on
        // the bench. The old HL-normalized `position` key must keep working.
        let json = """
        [{ "team": { "id": 47, "name": "Tottenham" }, "formation": "4-2-3-1",
           "startXI": [
             { "player": { "id": 265826, "pos": "G", "grid": "1:1", "name": "A. Kinský", "number": 31 } },
             { "player": { "id": 67972, "pos": "M", "grid": "3:2", "name": "C. Gallagher", "number": 8 } }
           ],
           "substitutes": [
             { "player": { "id": 465310, "pos": "M", "grid": null, "name": "L. Williams-Barnett", "number": 68 } }
           ] },
          { "team": { "id": 51, "name": "Brighton" }, "formation": "4-2-3-1",
           "startXI": [ { "player": { "id": 129058, "pos": "G", "grid": "1:1", "name": "B. Verbruggen", "number": 1 } } ],
           "substitutes": [] }]
        """
        let lineups = try #require(
            APIFootballMapper.mapLineups(Data(json.utf8), homeTeamID: 47, awayTeamID: 51)
        )
        #expect(lineups.home.players[0].position == .goalkeeper, "'pos' must feed position")
        #expect(lineups.home.players[0].grid == GridPosition(row: 1, col: 1))
        #expect(lineups.home.players[1].position == .midfielder)
        #expect(lineups.home.players[1].grid == GridPosition(row: 3, col: 2))
        #expect(lineups.home.substitutes.count == 1)
        #expect(lineups.home.substitutes[0].grid == nil, "bench entries carry no grid")
    }

    @Test("Grid column 1 is the team's own left — real Tottenham 4-2-3-1 from fixture 1557546")
    func gridColumnDirectionRegression() throws {
        // Full real startXI from the live fixture 1557546 detail payload.
        // The direction is a provider contract, not a guess: Robertson lines
        // up at left back (2:1) and Porro at right back (4:3), so col 1 must
        // never be mirrored to the team's right. Rows count from the GK line.
        let json = """
        [{ "team": { "id": 47, "name": "Tottenham" }, "formation": "4-2-3-1",
           "startXI": [
             { "player": { "id": 265826, "pos": "G", "grid": "1:1", "name": "A. Kinský", "number": 31 } },
             { "player": { "id": 265827, "pos": "D", "grid": "2:4", "name": "A. Gray", "number": 23 } },
             { "player": { "id": 265828, "pos": "D", "grid": "2:3", "name": "J. van Hecke", "number": 6 } },
             { "player": { "id": 265829, "pos": "D", "grid": "2:2", "name": "M. van de Ven", "number": 25 } },
             { "player": { "id": 265830, "pos": "D", "grid": "2:1", "name": "A. Robertson", "number": 6 } },
             { "player": { "id": 67972, "pos": "M", "grid": "3:2", "name": "C. Gallagher", "number": 8 } },
             { "player": { "id": 265831, "pos": "M", "grid": "3:1", "name": "Mateus Fernandes", "number": 42 } },
             { "player": { "id": 265832, "pos": "M", "grid": "4:3", "name": "Pedro Porro", "number": 20 } },
             { "player": { "id": 265833, "pos": "M", "grid": "4:2", "name": "L. Bergvall", "number": 28 } },
             { "player": { "id": 265834, "pos": "M", "grid": "4:1", "name": "M. Tel", "number": 11 } },
             { "player": { "id": 265835, "pos": "F", "grid": "5:1", "name": "Omar Marmoush", "number": 7 } }
           ],
           "substitutes": [] },
          { "team": { "id": 51, "name": "Brighton" }, "formation": "4-2-3-1",
           "startXI": [ { "player": { "id": 129058, "pos": "G", "grid": "1:1", "name": "B. Verbruggen", "number": 1 } } ],
           "substitutes": [] }]
        """
        let lineups = try #require(
            APIFootballMapper.mapLineups(Data(json.utf8), homeTeamID: 47, awayTeamID: 51)
        )
        let grid = Dictionary(uniqueKeysWithValues: lineups.home.players.compactMap { p in
            p.grid.map { (p.name, $0) }
        })
        #expect(grid["A. Robertson"] == GridPosition(row: 2, col: 1), "left back sits at col 1")
        #expect(grid["A. Gray"] == GridPosition(row: 2, col: 4), "right back sits at the highest col")
        #expect(grid["Pedro Porro"] == GridPosition(row: 4, col: 3), "right-sided midfielder stays right")
        #expect(grid["Omar Marmoush"] == GridPosition(row: 5, col: 1), "the striker is on the front row")
    }

    @Test("Malformed grid strings degrade to no position, not a dropped player")
    func malformedGrid() throws {
        let json = """
        [{ "team": { "id": 1, "name": "Home" }, "formation": "4-4-2",
           "startXI": [
             { "player": { "id": 1, "pos": "D", "grid": "abc", "name": "Bad" } },
             { "player": { "id": 2, "pos": "D", "grid": "9", "name": "Partial" } },
             { "player": { "id": 3, "pos": "D", "grid": "1:x", "name": "NonNumeric" } }
           ], "substitutes": [] },
          { "team": { "id": 2, "name": "Away" }, "formation": "4-4-2",
           "startXI": [], "substitutes": [] }]
        """
        let lineups = try #require(APIFootballMapper.mapLineups(Data(json.utf8), homeTeamID: 1, awayTeamID: 2))
        #expect(lineups.home.players.count == 3)
        #expect(lineups.home.players.allSatisfy { $0.grid == nil })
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
    /// Every calendar assertion in this suite runs against a fixed zone —
    /// never the test machine's default — because the bug under test
    /// (adjacent-day fixtures leaking into the selected day) is purely a
    /// timezone-calendar problem.
    static let istanbul = TimeZone(identifier: "Europe/Istanbul")!

    /// Fixtures from every relevant shape for discovery tests, all kicking
    /// off on Monday 2026-12-28 in Istanbul local time: the three enabled
    /// competitions, an unsupported league (must be dropped) and a fixture
    /// with no competition metadata at all (also dropped).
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

    /// Tue 2026-12-29 / Wed 2026-12-30 in Istanbul delivered as ONE mixed
    /// response — the exact shape that leaked Wednesday's fixtures under
    /// Tuesday before the local-day filter existed. Fixtures 404/405 keep a
    /// UTC calendar date on Tuesday while their Istanbul calendar date is
    /// Wednesday (00:30 and 02:59 local).
    private static let tuesdayWednesdayMix = """
    [
      { "fixture": { "id": 401, "status": { "short": "NS" }, "date": "2026-12-29T16:30:00+00:00" },
        "league": { "id": 39, "name": "Premier League", "country": "England" },
        "teams": { "home": { "id": 1, "name": "Tue Early" }, "away": { "id": 2, "name": "A" } } },
      { "fixture": { "id": 402, "status": { "short": "NS" }, "date": "2026-12-29T17:15:00+00:00" },
        "league": { "id": 39, "name": "Premier League", "country": "England" },
        "teams": { "home": { "id": 3, "name": "Tue Late" }, "away": { "id": 4, "name": "B" } } },
      { "fixture": { "id": 403, "status": { "short": "NS" }, "date": "2026-12-29T18:00:00+00:00" },
        "league": { "id": 203, "name": "Süper Lig", "country": "Türkiye" },
        "teams": { "home": { "id": 5, "name": "Tue SL" }, "away": { "id": 6, "name": "C" } } },
      { "fixture": { "id": 404, "status": { "short": "NS" }, "date": "2026-12-29T21:30:00+00:00" },
        "league": { "id": 39, "name": "Premier League", "country": "England" },
        "teams": { "home": { "id": 7, "name": "Wed 00:30" }, "away": { "id": 8, "name": "D" } } },
      { "fixture": { "id": 405, "status": { "short": "NS" }, "date": "2026-12-29T23:59:00+00:00" },
        "league": { "id": 39, "name": "Premier League", "country": "England" },
        "teams": { "home": { "id": 9, "name": "Wed 02:59" }, "away": { "id": 10, "name": "E" } } }
    ]
    """

    /// Parse "yyyy-MM-dd HH:mm" as a wall-clock instant in Istanbul.
    private func ist(_ text: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = Self.istanbul
        f.dateFormat = "yyyy-MM-dd HH:mm"
        guard let date = f.date(from: text) else {
            preconditionFailure("bad test date \(text)")
        }
        return date
    }

    private func makeProvider(_ transport: FakeTransport, timeZone: TimeZone? = nil)
        -> RemoteMatchProvider
    {
        RemoteMatchProvider(transport: transport, timeZone: timeZone ?? Self.istanbul)
    }

    /// A single local day exactly as MatchesViewModel requests it.
    private func day(_ ymd: String) -> (from: Date, to: Date) {
        (ist("\(ymd) 00:00"), ist("\(ymd) 23:59"))
    }

    // MARK: - Regression: a selected day shows only its own day

    @Test("selecting Tuesday drops the Wednesday fixtures mixed into the same response")
    func tuesdayShowsOnlyTuesday() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.tuesdayWednesdayMix, for: "fixtures:2026-12-29")
        let provider = makeProvider(transport)

        let matches = try await provider.matches(
            competitionID: nil, on: day("2026-12-29").from)

        #expect(matches.map(\.providerFixtureId) == [401, 402, 403],
                "Wednesday kickoffs (UTC-Tuesday 21:30 and 23:59 timestamps) never show under Tuesday")
        let calls = await transport.calls
        #expect(calls.count == 1, "one local day resolves to exactly one date query")
        #expect(calls[0].params == ["date": "2026-12-29", "timezone": "Europe/Istanbul"],
                "the query names the local day in the same timezone the UI groups by")
    }

    @Test("selecting Wednesday shows only Wednesday fixtures, including past-midnight kickoffs")
    func wednesdayShowsOnlyWednesday() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.tuesdayWednesdayMix, for: "fixtures:2026-12-30")
        let provider = makeProvider(transport)

        let matches = try await provider.matches(
            competitionID: nil, on: day("2026-12-30").from)

        #expect(matches.map(\.providerFixtureId) == [404, 405],
                "00:30 and 02:59 Istanbul kickoffs belong to Wednesday even though their UTC date is Tuesday")
    }

    @Test("the date parameter names the local calendar day, never the UTC day")
    func dateParamNamesLocalDay() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        // 00:30 Istanbul on the 30th is 21:30 UTC on the 29th.
        _ = try await makeProvider(transport).matches(
            competitionID: nil, on: ist("2026-12-30 00:30"))

        let calls = await transport.calls
        #expect(calls.count == 1)
        #expect(calls[0].params["date"] == "2026-12-30")
        #expect(calls[0].params["timezone"] == "Europe/Istanbul")
    }

    @Test("a UTC-afternoon device queries its own local day boundaries")
    func otherTimezones() async throws {
        // Same absolute instants, New York zone: what is Dec 30 in Istanbul
        // is still Dec 29/30 in New York — the query must follow New York.
        let newYork = TimeZone(identifier: "America/New_York")!
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        _ = try await makeProvider(transport, timeZone: newYork).matches(
            competitionID: nil, on: ist("2026-12-30 00:30"))
        let calls = await transport.calls
        #expect(calls[0].params["timezone"] == "America/New_York")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = newYork
        formatter.dateFormat = "yyyy-MM-dd"
        #expect(calls[0].params["date"] == formatter.string(from: ist("2026-12-30 00:30")))
    }

    @Test("queries carry only date + timezone — no league, season or from/to")
    func normalizedParams() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let provider = makeProvider(transport)
        _ = try await provider.matches(
            competitionID: 203, on: day("2026-12-28").from)

        let calls = await transport.calls
        #expect(calls.count == 1, "exactly one request for the single selected day")
        #expect(calls.map { $0.params["date"] ?? "" } == ["2026-12-28"],
                "only the selected day is ever queried — no neighbors")
        for call in calls {
            #expect(call.operation == "fixtures")
            #expect(Set(call.params.keys) == ["date", "timezone"],
                    "the normalized pair keeps the server cache key stable per day+zone")
        }
    }

    @Test("cache inputs isolate by date and by timezone")
    func cacheIsolation() async throws {
        // The proxy builds its shared cache key from exactly these normalized
        // params (normalizedCacheKey — verified in the TS suite), so distinct
        // (date, timezone) pairs must leave the provider as distinct sets.
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        let utcZone = TimeZone(secondsFromGMT: 0)!
        _ = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-29").from)
        _ = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-30").from)
        // Noon UTC on the 29th: the 29th on a UTC device (Istanbul's 29th
        // starts at 21:00 UTC the day before — each zone names its own day).
        let utcNoon = Date(timeIntervalSince1970: 1_798_502_400 + 43_200) // 2026-12-29T12:00Z
        _ = try await makeProvider(transport, timeZone: utcZone).matches(
            competitionID: nil, on: utcNoon)

        let params = await transport.calls.map(\.params)
        #expect(params[0] != params[1], "different days must not share a cache entry")
        #expect(params[0] != params[2], "same day in different zones must not share a cache entry")
        #expect(params[2] == ["date": "2026-12-29", "timezone": "UTC"])
    }

    @Test("provider timezone identifier: IANA, UTC and fixed offsets")
    func timezoneIdentifiers() throws {
        #expect(RemoteMatchProvider.providerTimezoneIdentifier(Self.istanbul) == "Europe/Istanbul")
        #expect(RemoteMatchProvider.providerTimezoneIdentifier(.gmt) == "UTC")
        #expect(RemoteMatchProvider.providerTimezoneIdentifier(
            TimeZone(secondsFromGMT: 3 * 3600)!) == "+03:00")
        #expect(RemoteMatchProvider.providerTimezoneIdentifier(
            TimeZone(secondsFromGMT: -5 * 3600 - 30 * 60)!) == "-05:30")
    }

    // MARK: - Discovery behaviour

    @Test("no dates given queries just today in the device timezone")
    func defaultsToToday() async throws {
        let transport = FakeTransport()
        let today = RemoteMatchProvider.dayString(.now, timeZone: Self.istanbul)
        await transport.respond(
            "[{ \"fixture\": { \"id\": 5, \"status\": { \"short\": \"NS\" }, \"date\": \"\(today)T12:00:00+03:00\" },"
            + " \"league\": { \"id\": 39, \"name\": \"PL\", \"country\": \"England\" },"
            + " \"teams\": { \"home\": { \"id\": 1, \"name\": \"A\" }, \"away\": { \"id\": 2, \"name\": \"B\" } } }]",
            for: "fixtures")
        let matches = try await makeProvider(transport).matches(
            competitionID: nil, on: .now)

        let calls = await transport.calls
        #expect(calls.count == 1)
        #expect(calls[0].params["date"] == today)
        #expect(calls[0].params["timezone"] == "Europe/Istanbul")
        #expect(matches.map(\.providerFixtureId) == [5])
    }

    @Test("a single-day query is one transport call with only date + timezone")
    func oneCallPerDay() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        _ = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-28").from)

        let calls = await transport.calls
        #expect(calls.count == 1)
        #expect(Set(calls[0].params.keys) == ["date", "timezone"])
    }

    @Test("a degraded proxy answer marks the day partial, fixtures intact")
    func partialDayPropagates() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures", partial: true)
        let result = try await makeProvider(transport).matchesResult(
            competitionID: nil, on: day("2026-12-28").from)
        #expect(result.partial, "the season-cache degradation marker reaches the caller")
        #expect(!result.matches.isEmpty)
    }

    @Test("a complete proxy answer leaves the day unmarked")
    func completeDayIsNotPartial() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures")
        let result = try await makeProvider(transport).matchesResult(
            competitionID: nil, on: day("2026-12-28").from)
        #expect(!result.partial)
    }

    @Test("date results are filtered to the enabled competitions; explicit filter narrows further")
    func competitionFiltering() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures:2026-12-28")
        let provider = makeProvider(transport)

        let all = try await provider.matches(
            competitionID: nil, on: day("2026-12-28").from)
        #expect(Set(all.map(\.competition.id)) == [39, 203, 2],
                "unsupported league 135 and the league-less fixture never surface")
        #expect(all.map(\.providerFixtureId) == [303, 302, 305], "sorted by kickoff")

        let plOnly = try await provider.matches(
            competitionID: 39, on: day("2026-12-28").from)
        #expect(plOnly.map(\.providerFixtureId) == [302])
    }

    @Test("missing competition metadata drops the fixture, never a fake row")
    func missingCompetitionMetadata() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.discoveryJSON, for: "fixtures:2026-12-28")
        let matches = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-28").from)
        #expect(!matches.contains { $0.providerFixtureId == 304 },
                "fixture without league.id cannot belong to a supported competition")
    }

    @Test("empty match day is a valid empty result, not an error")
    func emptyMatchDay() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        let matches = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-28").from)
        #expect(matches.isEmpty)
    }

    @Test("a day whose response is entirely adjacent-day fixtures comes back empty")
    func adjacentDayOnlyResponse() async throws {
        // Provider misbehaves: asked for Tuesday, answers with Wednesday only.
        let transport = FakeTransport()
        await transport.respond(Self.tuesdayWednesdayMix, for: "fixtures:2026-12-30")
        // Query a day whose whole response falls outside — Wednesday's own
        // fixtures are inside, so use Thursday, which the mix never covers.
        await transport.respond(Self.tuesdayWednesdayMix, for: "fixtures:2026-12-31")
        let matches = try await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-31").from)
        #expect(matches.isEmpty, "a stale or adjacent-day answer never fills the selected day")
    }

    @Test("a failing date rethrows its error — no silent fallback to another day's data")
    func failingDateRethrows() async throws {
        let transport = FakeTransport()
        await transport.fail(with: MatchProviderError.rateLimited)
        await #expect(throws: MatchProviderError.self) {
            _ = try await self.makeProvider(transport)
                .matches(competitionID: nil, on: day("2026-12-28").from)
        }
        // …and it queried only the requested day, never a neighbor.
        let neighborProbe = FakeTransport()
        await neighborProbe.fail(
            with: MatchProviderError.dateOutsideProviderWindow(detail: "try from"))
        _ = try? await makeProvider(neighborProbe)
            .matches(competitionID: nil, on: day("2027-01-10").from)
        let calls = await neighborProbe.calls
        #expect(calls.count == 1)
        #expect(calls[0].params["date"] == "2027-01-10")
    }

    @Test("provider quota exhaustion surfaces as its own typed error")
    func quotaError() async throws {
        let transport = FakeTransport()
        await transport.fail(with: MatchProviderError.quotaExhausted)
        do {
            _ = try await makeProvider(transport).matches(competitionID: nil, on: .now)
            Issue.record("expected a typed provider error")
        } catch let error as MatchProviderError {
            #expect(error == .quotaExhausted,
                    "the daily-limit case must survive the provider untouched")
        }
    }

    @Test("a single selected day never fans out to neighboring dates")
    func noNeighborQueries() async throws {
        let transport = FakeTransport()
        await transport.respond("[]", for: "fixtures")
        _ = try? await makeProvider(transport).matches(
            competitionID: nil, on: day("2026-12-28").from)
        let calls = await transport.calls
        #expect(calls.count == 1,
                "selecting one date issues exactly one request, not a week or a ±1 window")
        #expect(Set(calls.compactMap { $0.params["date"] }) == ["2026-12-28"])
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
        _ = try await provider.matches(competitionID: 39, on: .now)
        #expect(await gate.hits == 1)
    }
}

// MARK: - Error envelope mapping

struct ProxyErrorMappingTests {
    @Test("Normalized proxy codes map onto MatchProviderError")
    func mapping() throws {
        #expect(ProxyErrorMapper.map(code: "rate_limited", message: nil) == .rateLimited)
        #expect(ProxyErrorMapper.map(code: "quota_exhausted", message: nil) == .quotaExhausted)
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
        // The upstream's daily quota spent with nothing cached: its own
        // error case, distinct from a generic outage or the date window.
        #expect(classified == .quotaExhausted)

        let limited = Data(#"{ "error": { "code": "rate_limited", "retryable": true } }"#.utf8)
        #expect(
            SupabaseFootballProxyTransport.classify(FunctionsError.httpError(code: 429, data: limited))
                == .rateLimited
        )
        // Non-envelope failures (network, decode) stay unavailable.
        #expect(SupabaseFootballProxyTransport.classify(URLError(.timedOut)) == .unavailable)
    }

    @Test("a success envelope's partial flag decodes; older envelopes stay complete")
    func envelopePartialDecoding() throws {
        let degraded = Data("""
        { "operation": "fixtures", "cached": false, "freshness": "miss",
          "provider": "highlightly", "partial": true, "data": [], "paging": null }
        """.utf8)
        let envelope = try JSONDecoder().decode(ProxyEnvelope.self, from: degraded)
        #expect(envelope.partial == true)
        #expect(envelope.provider == "highlightly")

        // Envelopes written before the season cache have no field at all.
        let legacy = Data("""
        { "operation": "fixtures", "cached": true, "freshness": "hit", "data": [], "paging": null }
        """.utf8)
        #expect(try JSONDecoder().decode(ProxyEnvelope.self, from: legacy).partial == nil)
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

// MARK: - Provider routing (Highlightly fallback)

struct ProviderRoutingTests {
    private static let istanbul = TimeZone(identifier: "Europe/Istanbul")!

    /// One HL-shaped (already AF-normalized) fixture: big provider id,
    /// an id API-Football would never mint.
    private static let bigIdFixtureJSON = """
    [{ "fixture": { "id": 1337000123, "status": { "short": "FT", "elapsed": 90 },
                    "date": "2027-01-02T17:00:00+00:00" },
       "league": { "id": 39, "name": "Premier League", "country": "England" },
       "teams": { "home": { "id": 1, "name": "HL Home" }, "away": { "id": 2, "name": "HL Away" } },
       "goals": { "home": 2, "away": 4 } }]
    """

    private func dayStart(_ ymd: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.istanbul
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = Self.istanbul
        formatter.dateFormat = "yyyy-MM-dd"
        return calendar.startOfDay(for: formatter.date(from: ymd)!)
    }

    @Test("the default day query is unpinned and its fixtures carry api-football")
    func defaultDayQueryIsUnpinned() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.bigIdFixtureJSON, for: "fixtures:2027-01-02")
        let provider = RemoteMatchProvider(transport: transport, timeZone: Self.istanbul)

        let matches = try await provider.matches(competitionID: nil, on: dayStart("2027-01-02"))

        #expect(matches.map(\.provider) == [.apiFootball])
        let calls = await transport.calls
        #expect(calls[0].params["provider"] == nil,
                "the primary path sends no provider pin so the proxy runs AF-first with fallback")
    }

    @Test("a pinned Highlightly query forwards the pin and tags its fixtures")
    func pinnedHighlightlyDayQuery() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.bigIdFixtureJSON, for: "fixtures:2027-01-02",
                                provider: .highlightly)
        let provider = RemoteMatchProvider(transport: transport, timeZone: Self.istanbul)

        let matches = try await provider.matches(
            competitionID: nil, on: dayStart("2027-01-02"), provider: .highlightly)

        #expect(matches.map(\.provider) == [.highlightly])
        #expect(matches.first?.providerFixtureId == 1337000123)
        let calls = await transport.calls
        #expect(calls[0].params["provider"] == "highlightly")
    }

    @Test("detail lookups forward the provider pin so the id resolves upstream")
    func detailLookupsForwardPin() async throws {
        let transport = FakeTransport()
        await transport.respond(Self.bigIdFixtureJSON, provider: .highlightly)
        let provider = RemoteMatchProvider(transport: transport, timeZone: Self.istanbul)

        let pinned = try await provider.match(fixtureID: 1337000123, provider: .highlightly)
        #expect(pinned?.provider == .highlightly)

        _ = try await provider.lineups(fixtureID: 1337000123, provider: .highlightly)
        _ = try await provider.match(fixtureID: 1337000123) // legacy AF path

        let calls = await transport.calls
        #expect(calls.map { $0.params["provider"] } == ["highlightly", "highlightly", nil],
                "only pinned lookups carry the provider parameter")
    }

    @Test("capabilities widens the date gate from the proxy status payload")
    func capabilitiesFromStatus() async throws {
        let transport = FakeTransport()
        await transport.respond("""
        { "providers": {
            "api-football": { "configured": true, "plan": "free",
                              "dateRange": { "from": "2026-12-28", "to": "2026-12-30" } },
            "highlightly": { "configured": true, "plan": "basic" } },
          "supportedDateRange": { "from": "2026-11-29", "to": "2027-01-28" } }
        """, for: "status")
        let provider = RemoteMatchProvider(transport: transport, timeZone: Self.istanbul)

        let capabilities = try #require(await provider.capabilities())
        #expect(capabilities.highlightlyConfigured)
        let range = try #require(capabilities.supportedDateRange)
        // The window names whole calendar days: [startOfDay(from),
        // startOfDay(to)+1) in the provider's timezone.
        #expect(range.start == dayStart("2026-11-29"))
        #expect(range.end == dayStart("2027-01-29"))
        #expect(range.contains(dayStart("2027-01-28")), "the last day of the window answers")

        let calls = await transport.calls
        #expect(calls.first?.operation == "status")
    }

    @Test("a status payload without a fallback window keeps the narrow local gate")
    func capabilitiesWithoutFallback() async throws {
        let transport = FakeTransport()
        await transport.respond("""
        { "providers": {
            "api-football": { "configured": true, "plan": "free",
                              "dateRange": { "from": "2026-12-28", "to": "2026-12-30" } },
            "highlightly": { "configured": false, "plan": null } },
          "supportedDateRange": null }
        """, for: "status")
        let provider = RemoteMatchProvider(transport: transport, timeZone: Self.istanbul)

        let capabilities = try #require(await provider.capabilities())
        #expect(!capabilities.highlightlyConfigured)
        #expect(capabilities.supportedDateRange == nil)
    }
}
