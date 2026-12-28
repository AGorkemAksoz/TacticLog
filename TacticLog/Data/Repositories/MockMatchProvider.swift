import Foundation

/// Mock football data covering the three MVP competitions and every match
/// state the UI must handle: upcoming, live, halftime, finished, postponed,
/// confirmed lineups, and "lineup not available".
///
/// League ids are verified against API-Football documentation and its
/// league-id registry: Premier League = 39, Süper Lig = 203,
/// UEFA Champions League = 2. (Note: 307 is the Saudi Pro League, not the
/// Süper Lig.) Live verification through /leagues with the account key runs
/// as the first Edge-Function smoke check. Team ids remain tentative until
/// checked against /teams in Milestone 2. All fixture data here is mock data.
enum MockFootballData {
    // MARK: Competitions
    static let premierLeague = Competition(id: 39, name: "Premier League", country: "England")
    static let superLig = Competition(id: 203, name: "Süper Lig", country: "Türkiye")
    static let championsLeague = Competition(id: 2, name: "Champions League", country: "Europe")

    static var allCompetitions: [Competition] { [premierLeague, superLig, championsLeague] }

    // MARK: Teams
    static let arsenal = Team(id: 42, name: "Arsenal", code: "ARS")
    static let manCity = Team(id: 50, name: "Man City", code: "MCI")
    static let liverpool = Team(id: 40, name: "Liverpool", code: "LIV")
    static let everton = Team(id: 43, name: "Everton", code: "EVE")
    static let newcastle = Team(id: 48, name: "Newcastle", code: "NEW")
    static let astonVilla = Team(id: 66, name: "Aston Villa", code: "AVL")
    static let galatasaray = Team(id: 325, name: "Galatasaray", code: "GS")
    static let fenerbahce = Team(id: 326, name: "Fenerbahçe", code: "FB")
    static let besiktas = Team(id: 323, name: "Beşiktaş", code: "BJK")
    static let trabzonspor = Team(id: 327, name: "Trabzonspor", code: "TS")
    static let realMadrid = Team(id: 541, name: "Real Madrid", code: "RMA")
    static let bayern = Team(id: 157, name: "Bayern München", code: "FCB")
    static let inter = Team(id: 505, name: "Inter", code: "INT")
    static let psv = Team(id: 180, name: "PSV", code: "PSV")

    // MARK: Fixtures

    /// Ten fixtures around the current date so the Matches tab always has
    /// upcoming, live and finished content when running the app.
    static func matches(now: Date = .now) -> [FootballMatch] {
        let calendar = Calendar.current
        func day(_ offset: Int, hour: Int, minute: Int = 0) -> Date {
            let base = calendar.date(byAdding: .day, value: offset, to: now) ?? now
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
        }

        return [
            FootballMatch(
                providerFixtureId: 900_001,
                homeTeam: arsenal, awayTeam: manCity,
                competition: premierLeague,
                kickoffDate: day(0, hour: 13),
                status: .live(minute: nil, elapsed: 64),
                score: MatchScore(home: 1, away: 1),
                venue: "Emirates Stadium"
            ),
            FootballMatch(
                providerFixtureId: 900_002,
                homeTeam: galatasaray, awayTeam: fenerbahce,
                competition: superLig,
                kickoffDate: day(0, hour: 14, minute: 30),
                status: .live(minute: nil, elapsed: 78),
                score: MatchScore(home: 2, away: 1),
                venue: "RAMS Park"
            ),
            FootballMatch(
                providerFixtureId: 900_003,
                homeTeam: liverpool, awayTeam: everton,
                competition: premierLeague,
                kickoffDate: day(0, hour: 15, minute: 30),
                status: .halftime,
                score: MatchScore(home: 0, away: 0),
                venue: "Anfield"
            ),
            FootballMatch(
                providerFixtureId: 900_004,
                homeTeam: realMadrid, awayTeam: bayern,
                competition: championsLeague,
                kickoffDate: day(1, hour: 21),
                status: .scheduled,
                venue: "Santiago Bernabéu"
            ),
            FootballMatch(
                providerFixtureId: 900_005,
                homeTeam: inter, awayTeam: psv,
                competition: championsLeague,
                kickoffDate: day(1, hour: 18, minute: 45),
                status: .scheduled,
                venue: "San Siro"
            ),
            FootballMatch(
                providerFixtureId: 900_006,
                homeTeam: newcastle, awayTeam: astonVilla,
                competition: premierLeague,
                kickoffDate: day(2, hour: 16),
                status: .scheduled,
                venue: "St. James' Park"
            ),
            FootballMatch(
                providerFixtureId: 900_007,
                homeTeam: besiktas, awayTeam: trabzonspor,
                competition: superLig,
                kickoffDate: day(2, hour: 20),
                status: .scheduled,
                venue: "Tüpraş Stadyumu"
            ),
            FootballMatch(
                providerFixtureId: 900_008,
                homeTeam: manCity, awayTeam: liverpool,
                competition: premierLeague,
                kickoffDate: day(-1, hour: 17, minute: 30),
                status: .finished,
                score: MatchScore(home: 3, away: 1),
                venue: "Etihad Stadium"
            ),
            FootballMatch(
                providerFixtureId: 900_009,
                homeTeam: fenerbahce, awayTeam: besiktas,
                competition: superLig,
                kickoffDate: day(-2, hour: 19, minute: 45),
                status: .finished,
                score: MatchScore(home: 1, away: 2),
                venue: "Ülker Stadyumu"
            ),
            FootballMatch(
                providerFixtureId: 900_010,
                homeTeam: bayern, awayTeam: realMadrid,
                competition: championsLeague,
                kickoffDate: day(-3, hour: 21),
                status: .postponed,
                venue: "Allianz Arena"
            ),
        ]
    }

    // MARK: Lineups

    /// Lineups are available for the two headline live fixtures and the
    /// recent fixtures; everything else exercises the "not announced" state.
    static func lineups(fixtureID: Int) -> MatchLineups? {
        switch fixtureID {
        case 900_001:
            return MatchLineups(home: arsenalLineup, away: manCityLineup)
        case 900_002:
            return MatchLineups(home: galatasarayLineup, away: fenerbahceLineup)
        case 900_008:
            return MatchLineups(home: manCityLineup, away: liverpoolLineup)
        default:
            return nil
        }
    }

    // MARK: Events

    static func events(fixtureID: Int) -> [MatchEvent] {
        switch fixtureID {
        case 900_001:
            return [
                MatchEvent(id: 1, minute: 14, type: .goal, teamSide: .home, primaryPlayerName: "Saka", detail: "Assist: Ødegaard"),
                MatchEvent(id: 2, minute: 22, type: .goal, teamSide: .away, primaryPlayerName: "Haaland", detail: "Assist: De Bruyne"),
                MatchEvent(id: 3, minute: 41, type: .cardYellow, teamSide: .away, primaryPlayerName: "Rúben Dias", detail: nil),
                MatchEvent(id: 4, minute: 58, type: .substitution, teamSide: .away, primaryPlayerName: "Foden", detail: "Off: Grealish"),
                MatchEvent(id: 5, minute: 61, type: .substitution, teamSide: .home, primaryPlayerName: "Trossard", detail: "Off: Martinelli"),
            ]
        case 900_002:
            return [
                MatchEvent(id: 1, minute: 12, type: .goal, teamSide: .home, primaryPlayerName: "Osimhen", detail: nil),
                MatchEvent(id: 2, minute: 38, type: .goal, teamSide: .away, primaryPlayerName: "Džeko", detail: "Penalty"),
                MatchEvent(id: 3, minute: 55, type: .goal, teamSide: .home, primaryPlayerName: "Barış Alper", detail: "Assist: Mertens"),
                MatchEvent(id: 4, minute: 70, type: .cardYellow, teamSide: .home, primaryPlayerName: "Torreira", detail: nil),
            ]
        case 900_008:
            return [
                MatchEvent(id: 1, minute: 9, type: .goal, teamSide: .home, primaryPlayerName: "Haaland", detail: nil),
                MatchEvent(id: 2, minute: 34, type: .goal, teamSide: .away, primaryPlayerName: "Salah", detail: "Counter attack"),
                MatchEvent(id: 3, minute: 67, type: .goal, teamSide: .home, primaryPlayerName: "Foden", detail: "Assist: De Bruyne"),
                MatchEvent(id: 4, minute: 88, type: .goal, teamSide: .home, primaryPlayerName: "Haaland", detail: "Assist: Bernardo Silva"),
                MatchEvent(id: 5, minute: 90, type: .cardRed, teamSide: .away, primaryPlayerName: "Tarkowski", detail: "Second yellow"),
            ]
        default:
            return []
        }
    }

    // MARK: Squad builders

    private static func player(_ id: Int, _ number: Int, _ name: String, _ position: PlayerPosition) -> Player {
        Player(id: id, name: name, shirtNumber: number, position: position)
    }

    private static var arsenalLineup: TeamLineup {
        TeamLineup(team: arsenal, formation: Formation(label: "4-3-3"), players: [
            player(1001, 22, "Raya", .goalkeeper),
            player(1002, 4, "White", .defender),
            player(1003, 2, "Saliba", .defender),
            player(1004, 6, "Gabriel", .defender),
            player(1005, 12, "Timber", .defender),
            player(1006, 5, "Partey", .midfielder),
            player(1007, 41, "Rice", .midfielder),
            player(1008, 8, "Ødegaard", .midfielder),
            player(1009, 7, "Saka", .forward),
            player(1010, 29, "Havertz", .forward),
            player(1011, 11, "Martinelli", .forward),
        ], isConfirmed: true)
    }

    private static var manCityLineup: TeamLineup {
        TeamLineup(team: manCity, formation: Formation(label: "3-2-4-1"), players: [
            player(2001, 31, "Ederson", .goalkeeper),
            player(2002, 2, "Walker", .defender),
            player(2003, 3, "Rúben Dias", .defender),
            player(2004, 24, "Gvardiol", .defender),
            player(2005, 16, "Rodri", .midfielder),
            player(2006, 8, "Kovacić", .midfielder),
            player(2007, 20, "Bernardo Silva", .midfielder),
            player(2008, 17, "De Bruyne", .midfielder),
            player(2009, 47, "Foden", .midfielder),
            player(2010, 11, "Doku", .forward),
            player(2011, 9, "Haaland", .forward),
        ], isConfirmed: true)
    }

    private static var galatasarayLineup: TeamLineup {
        TeamLineup(team: galatasaray, formation: Formation(label: "4-2-3-1"), players: [
            player(3001, 1, "Uğurcan", .goalkeeper),
            player(3002, 25, "Singo", .defender),
            player(3003, 4, "Sanchez", .defender),
            player(3004, 53, "Abdülkerim", .defender),
            player(3005, 13, "Eren", .defender),
            player(3006, 5, "Sara", .midfielder),
            player(3007, 6, "Torreira", .midfielder),
            player(3008, 7, "Barış Alper", .midfielder),
            player(3009, 10, "Mertens", .midfielder),
            player(3010, 11, "Yılmaz", .midfielder),
            player(3011, 45, "Osimhen", .forward),
        ], isConfirmed: true)
    }

    private static var fenerbahceLineup: TeamLineup {
        TeamLineup(team: fenerbahce, formation: Formation(label: "4-3-3"), players: [
            player(4001, 40, "Livaković", .goalkeeper),
            player(4002, 21, "Osayi-Samuel", .defender),
            player(4003, 4, "Škriniar", .defender),
            player(4004, 3, "Djiku", .defender),
            player(4005, 22, "Levent", .defender),
            player(4006, 5, "Amrabat", .midfielder),
            player(4007, 8, "Szymański", .midfielder),
            player(4008, 10, "Tadić", .midfielder),
            player(4009, 7, "Kadıoğlu", .forward),
            player(4010, 17, "En-Nesyri", .forward),
            player(4011, 9, "Džeko", .forward),
        ], isConfirmed: true)
    }

    private static var liverpoolLineup: TeamLineup {
        TeamLineup(team: liverpool, formation: Formation(label: "4-3-3"), players: [
            player(5001, 1, "Alisson", .goalkeeper),
            player(5002, 66, "Alexander-Arnold", .defender),
            player(5003, 4, "Van Dijk", .defender),
            player(5004, 2, "Konaté", .defender),
            player(5005, 26, "Robertson", .defender),
            player(5006, 38, "Gravenberch", .midfielder),
            player(5007, 17, "Jones", .midfielder),
            player(5008, 8, "Szoboszlai", .midfielder),
            player(5009, 11, "Salah", .forward),
            player(5010, 9, "Núñez", .forward),
            player(5011, 7, "Díaz", .forward),
        ], isConfirmed: true)
    }
}

/// Mock implementation of `MatchProviding`. Marked clearly as mock:
/// replace with the Edge-Function-backed provider in Milestone 2.
struct MockMatchProvider: MatchProviding {
    var simulatedLatency: Duration? = Duration.milliseconds(300)

    func matches(competitionID: Int?, from: Date?, to: Date?) async throws -> [FootballMatch] {
        await simulateLatency()
        return MockFootballData.matches().filter { match in
            if let competitionID, match.competition.id != competitionID { return false }
            if let from, match.kickoffDate < from { return false }
            if let to, match.kickoffDate > to { return false }
            return true
        }
        .sorted { $0.kickoffDate < $1.kickoffDate }
    }

    func match(fixtureID: Int) async throws -> FootballMatch? {
        await simulateLatency()
        return MockFootballData.matches().first { $0.providerFixtureId == fixtureID }
    }

    func lineups(fixtureID: Int) async throws -> MatchLineups? {
        await simulateLatency()
        return MockFootballData.lineups(fixtureID: fixtureID)
    }

    func events(fixtureID: Int) async throws -> [MatchEvent] {
        await simulateLatency()
        return MockFootballData.events(fixtureID: fixtureID)
    }

    private func simulateLatency() async {
        guard let simulatedLatency else { return }
        try? await Task.sleep(for: simulatedLatency)
    }
}
