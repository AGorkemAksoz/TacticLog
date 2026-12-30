import Foundation

// MARK: - DTO → domain mapping
//
// Explicit, total mappers: every provider oddity (missing teams, unknown
// status short codes, malformed dates, null scores, absent lineups) maps to
// a defined domain value. No force-unwraps; a fixture we cannot interpret is
// skipped by the caller via the failable `mapFixture` rather than guessed at.

enum APIFootballMapper {
    // MARK: Fixtures

    /// Maps one `/fixtures` entry. Returns nil only when the fixture is
    /// unusable (no id, no teams or no parseable kickoff date).
    /// `provider` tags the fixture with the upstream that produced the
    /// payload; ids are only unique within that provider's id space.
    static func mapFixture(_ dto: APIFootballFixtureDTO, provider: MatchDataProviderID = .apiFootball) -> FootballMatch? {
        guard let id = dto.fixture?.id,
              let homeRef = dto.teams?.home, let homeName = homeRef.name,
              let awayRef = dto.teams?.away, let awayName = awayRef.name,
              let dateText = dto.fixture?.date,
              let kickoff = parseDate(dateText)
        else { return nil }

        let leagueID = dto.league?.id ?? 0
        let competition = Competition(
            id: leagueID,
            name: dto.league?.name ?? "Unknown League",
            country: dto.league?.country ?? "Unknown",
            logoURL: url(dto.league?.logo)
        )

        let status = mapStatus(dto.fixture?.status)
        let score = mapScore(goals: dto.goals, score: dto.score, status: status)
        let venueName = dto.fixture?.venue?.name.flatMap { $0.isEmpty ? nil : $0 }

        return FootballMatch(
            providerFixtureId: id,
            provider: provider,
            homeTeam: mapTeam(ref: homeRef, fallbackName: homeName),
            awayTeam: mapTeam(ref: awayRef, fallbackName: awayName),
            competition: competition,
            kickoffDate: kickoff,
            status: status,
            score: score,
            venue: venueName
        )
    }

    static func mapFixtures(_ data: Data, provider: MatchDataProviderID = .apiFootball) -> [FootballMatch] {
        (try? JSONDecoder().decode([APIFootballFixtureDTO].self, from: data))?
            .compactMap { mapFixture($0, provider: provider) } ?? []
    }

    // MARK: Status

    /// Status short codes are an open set upstream; anything unrecognised is
    /// treated as scheduled (the safest pre-match state).
    static func mapStatus(_ status: APIFootballFixtureDTO.Core.Status?) -> MatchStatus {
        let short = (status?.short ?? "").uppercased()
        let elapsed = status?.elapsed
        let extra = status?.extra

        switch short {
        case "1H", "2H", "LIVE", "ET", "BT", "INT", "SUSP", "P":
            // "P" is a penalty shootout in progress; SUSP/INT fixtures are
            // unfinished and can resume with their scores intact.
            let minute = elapsed
            let displayElapsed = elapsed.map { $0 + (extra ?? 0) }
            return .live(minute: minute, elapsed: displayElapsed)
        case "HT":
            return .halftime
        case "FT", "FIN", "AET", "PEN", "WO", "AWO", "AOT", "AWD":
            // AWD is the v3-documented technical loss: the match is over
            // with a result. AWO is not a documented short; it stays as an
            // unverified alias.
            return .finished
        case "PST", "PSTP", "POSTP", "ANC":
            // PST is the v3-documented postponed code, observed in a saved
            // 2026-12-29 fixture payload. PSTP and ANC are unverified
            // aliases; POSTP is our own proxy's postponed label.
            return .postponed
        case "ABD", "ABAN", "ABN":
            return .abandoned
        case "CANC":
            return .cancelled
        default: // NS, NST, TBD and unknown codes
            return .scheduled
        }
    }

    /// Current or final score. Null goal counts (pre-match, postponed) stay
    /// nil; once finished the fulltime block wins over the running totals.
    static func mapScore(
        goals: APIFootballFixtureDTO.Goals?,
        score: APIFootballFixtureDTO.Score?,
        status: MatchStatus
    ) -> MatchScore? {
        if status.isFinished,
           let fulltime = score?.fulltime,
           let home = fulltime.home, let away = fulltime.away {
            return MatchScore(home: home, away: away)
        }
        guard let home = goals?.home, let away = goals?.away else { return nil }
        return MatchScore(home: home, away: away)
    }

    // MARK: Lineups

    /// Maps a `/fixtures/lineups` payload. Side assignment comes from the
    /// fixture's home/away ids because the lineup payload itself carries no
    /// home/away marker. Nil when either side's data is absent.
    static func mapLineups(
        _ data: Data,
        homeTeamID: Int,
        awayTeamID: Int
    ) -> MatchLineups? {
        let dtos = (try? JSONDecoder().decode([APIFootballLineupDTO].self, from: data)) ?? []
        return mapLineups(dtos, homeTeamID: homeTeamID, awayTeamID: awayTeamID)
    }

    static func mapLineups(
        _ dtos: [APIFootballLineupDTO],
        homeTeamID: Int,
        awayTeamID: Int
    ) -> MatchLineups? {
        guard !dtos.isEmpty else { return nil }

        var home: TeamLineup?
        var away: TeamLineup?
        for dto in dtos {
            guard let teamID = dto.team?.id else { continue }
            let lineup = mapTeamLineup(dto, fallbackTeamID: teamID)
            switch teamID {
            case homeTeamID: home = lineup
            case awayTeamID: away = lineup
            default: break
            }
        }
        guard let home, let away else { return nil }
        return MatchLineups(home: home, away: away)
    }

    static func mapTeamLineup(
        _ dto: APIFootballLineupDTO,
        fallbackTeamID: Int
    ) -> TeamLineup {
        let team = Team(
            id: dto.team?.id ?? fallbackTeamID,
            name: dto.team?.name ?? "Unknown",
            code: teamCode(from: dto.team?.name),
            logoURL: url(dto.team?.logo)
        )
        // Providers label formations freely ("3-1-4-2" …); Formation parses
        // any line-count label, so nothing depends on the board's template
        // list being exhaustive.
        let formation = dto.formation.flatMap { Formation(label: $0) }
        let starters = (dto.startXI ?? []).compactMap { mapPlayer($0.player) }
        let bench = (dto.substitutes ?? []).compactMap { mapPlayer($0.player) }
        // Confirmed lineups exist only when eleven players are listed.
        return TeamLineup(
            team: team,
            formation: formation,
            players: starters,
            substitutes: bench,
            isConfirmed: starters.count >= 11
        )
    }

    static func mapPlayer(_ ref: APIFootballLineupDTO.PlayerEntry.PlayerRef?) -> Player? {
        guard let id = ref?.id, let name = ref?.name else { return nil }
        return Player(
            id: id,
            name: name,
            shirtNumber: ref?.number,
            position: mapPosition(ref?.pos ?? ref?.position),
            grid: GridPosition(parsing: ref?.grid)
        )
    }

    /// Provider positions are "G"/"D"/"M"/"F" and occasionally empty or
    /// verbose; anything unrecognised becomes midfielder rather than being
    /// dropped — the player still matters tactically.
    static func mapPosition(_ raw: String?) -> PlayerPosition {
        switch raw?.trimmingCharacters(in: .whitespaces).uppercased() {
        case "G", "GOALKEEPER": .goalkeeper
        case "D", "DEFENDER": .defender
        case "F", "FORWARD", "ATTACKER": .forward
        default: .midfielder
        }
    }

    // MARK: Events

    /// Maps an `/fixtures/events` payload. `teamSide` resolves against the
    /// fixture's team ids and stays nil for neutral/unmappable entries.
    static func mapEvents(
        _ data: Data,
        homeTeamID: Int,
        awayTeamID: Int
    ) -> [MatchEvent] {
        let dtos = (try? JSONDecoder().decode([APIFootballEventDTO].self, from: data)) ?? []
        return mapEvents(dtos, homeTeamID: homeTeamID, awayTeamID: awayTeamID)
    }

    static func mapEvents(
        _ dtos: [APIFootballEventDTO],
        homeTeamID: Int,
        awayTeamID: Int
    ) -> [MatchEvent] {
        return dtos.enumerated().compactMap { index, dto in
            let type = mapEventType(type: dto.type, detail: dto.detail)
            let side: TeamSide?
            switch dto.team?.id {
            case homeTeamID: side = .home
            case awayTeamID: side = .away
            default: side = nil
            }
            return MatchEvent(
                id: index,
                minute: dto.time?.elapsed,
                addedTime: dto.time?.extra,
                type: type,
                teamSide: side,
                primaryPlayerName: dto.player?.name,
                outOrAssistPlayerName: dto.assist?.name,
                detail: dto.detail ?? dto.comments
            )
        }
    }

    /// Provider event `type` is one of Goal/Card/Subst/Var with a `detail`
    /// discriminator; unknown combinations degrade to `.other`. Goal details
    /// distinguish penalty, own-goal and missed-penalty variants — a missed
    /// penalty must never be counted or rendered as a goal.
    static func mapEventType(type: String?, detail: String?) -> MatchEvent.EventType {
        let detail = detail ?? ""
        switch type?.lowercased() {
        case "goal":
            if detail.localizedCaseInsensitiveContains("own") { return .ownGoal }
            if detail.localizedCaseInsensitiveContains("miss") { return .missedPenalty }
            if detail.localizedCaseInsensitiveContains("penalty") { return .penalty }
            return .goal
        case "card":
            if detail.localizedCaseInsensitiveContains("red") { return .cardRed }
            if detail.localizedCaseInsensitiveContains("yellow") { return .cardYellow }
            return .other
        case "subst":
            return .substitution
        case "var":
            return .varDecision
        default:
            return .other
        }
    }

    // MARK: Leagues

    static func mapLeagues(_ data: Data) -> [Competition] {
        (try? JSONDecoder().decode([APIFootballLeagueDTO].self, from: data))?
            .compactMap { dto -> Competition? in
                guard let id = dto.league?.id, let name = dto.league?.name else { return nil }
                return Competition(
                    id: id,
                    name: name,
                    country: dto.country?.name ?? "Unknown",
                    logoURL: url(dto.league?.logo)
                )
            } ?? []
    }

    // MARK: Shared helpers

    /// ISO-8601 with offsets ("2026-12-30T19:00:00+00:00"), plus a
    /// date-only fallback for coarser payloads.
    static func parseDate(_ text: String) -> Date? {
        if let date = iso8601WithSeconds.date(from: text) ?? iso8601Basic.date(from: text) {
            return date
        }
        return dateOnly.date(from: text)
    }

    private static let iso8601WithSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let iso8601Basic: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let dateOnly: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func url(_ string: String?) -> URL? {
        guard let string, !string.isEmpty else { return nil }
        return URL(string: string)
    }

    /// API-Football has no three-letter team codes; derive a stable badge
    /// code from the name ("Arsenal" → "ARS").
    static func teamCode(from name: String?) -> String {
        let letters = (name ?? "").unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return "—" }
        return String(String.UnicodeScalarView(letters.prefix(3))).uppercased()
    }

    static func mapTeam(ref: APIFootballFixtureDTO.TeamRef, fallbackName: String) -> Team {
        Team(
            id: ref.id ?? -1,
            name: ref.name ?? fallbackName,
            code: teamCode(from: ref.name ?? fallbackName),
            logoURL: url(ref.logo)
        )
    }
}
