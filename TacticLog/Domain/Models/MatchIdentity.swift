import Foundation

/// One (provider, fixture id) address for a match. A journal's primary key
/// is its first address; cross-provider linking stores the other providers'
/// ids as additional references so the next open is an exact hit.
struct FixtureRef: Hashable, Codable {
    let provider: MatchDataProviderID
    let fixtureId: Int

    /// Storage form for the `linkedRefsRaw` column: "<provider raw>:<fixture id>".
    var storageKey: String { "\(provider.rawValue):\(fixtureId)" }

    init(provider: MatchDataProviderID, fixtureId: Int) {
        self.provider = provider
        self.fixtureId = fixtureId
    }

    /// Inverse of `storageKey`; nil for anything this build cannot address.
    init?(storageKey: String) {
        guard let separator = storageKey.lastIndex(of: ":") else { return nil }
        let providerRaw = String(storageKey[..<separator])
        guard
            let provider = MatchDataProviderID(rawValue: providerRaw),
            let fixtureId = Int(storageKey[storageKey.index(after: separator)...])
        else { return nil }
        self.provider = provider
        self.fixtureId = fixtureId
    }
}

/// Cross-provider match identity. Fixture ids, team ids and logo URLs are
/// provider-owned and never comparable across providers, so the approved
/// link rule is deliberately narrow: link two fixtures only when they share
/// the same competition, the same kickoff instant, and both team names
/// match — exactly equal after trimming, case-folding and whitespace
/// collapsing, or a pair verified from saved provider payloads.
enum MatchIdentity {

    /// Canonical name form for comparison: trimmed, inner whitespace runs
    /// collapsed to one space, case-folded.
    static func normalizedName(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .folding(options: .caseInsensitive, locale: nil)
    }

    /// Team display-name pairs the two providers were observed using for
    /// the same club, extracted by joining every saved payload pair on
    /// (competition, kickoff) — never invented, never fuzzy. Each entry
    /// holds the two normalized names of one verified pair.
    ///
    /// Sole verified pair: API-Football fixture 1557545 names the home
    /// side "Newcastle" while Highlightly fixture 1325471579 names the
    /// same club "Newcastle United" — Premier League (39/33973), kickoff
    /// 2026-12-30T19:30Z, with "Nottingham Forest" identical on the away
    /// side of both payloads. All other name differences across the
    /// saved payloads were distinct fixtures sharing a kickoff slot.
    static let verifiedNamePairs: Set<Set<String>> = [
        ["newcastle", "newcastle united"],
    ]

    /// True when the normalized names are equal, or a verified pair.
    static func namesMatch(_ name: String, _ otherName: String) -> Bool {
        let a = normalizedName(name), b = normalizedName(otherName)
        if a == b { return true }
        return verifiedNamePairs.contains { $0.contains(a) && $0.contains(b) }
    }

    /// Competition comparison. Provider league ids decide whenever the
    /// stored side has one; journals written before snapshots stored a
    /// competition id fall back to the competition name, which both
    /// providers normalize identically for the supported competitions.
    static func competitionsMatch(
        leagueId: Int?, leagueName: String,
        otherLeagueId: Int?, otherLeagueName: String
    ) -> Bool {
        if let leagueId, let otherLeagueId {
            return leagueId == otherLeagueId
        }
        return normalizedName(leagueName) == normalizedName(otherLeagueName)
    }

    /// The link rule itself.
    static func isSameMatch(
        leagueId: Int?,
        leagueName: String,
        kickoff: Date,
        homeName: String,
        awayName: String,
        otherLeagueId: Int?,
        otherLeagueName: String,
        otherKickoff: Date,
        otherHomeName: String,
        otherAwayName: String
    ) -> Bool {
        guard competitionsMatch(
            leagueId: leagueId, leagueName: leagueName,
            otherLeagueId: otherLeagueId, otherLeagueName: otherLeagueName)
        else { return false }
        guard kickoff == otherKickoff else { return false }
        return namesMatch(homeName, otherHomeName) && namesMatch(awayName, otherAwayName)
    }

    /// Stored journal snapshot versus a freshly served match.
    static func isSameMatch(_ snapshot: MatchSnapshotInfo, _ match: FootballMatch) -> Bool {
        isSameMatch(
            leagueId: snapshot.competitionID,
            leagueName: snapshot.competitionName,
            kickoff: snapshot.kickoffDate,
            homeName: snapshot.homeTeamName,
            awayName: snapshot.awayTeamName,
            otherLeagueId: match.competition.id,
            otherLeagueName: match.competition.name,
            otherKickoff: match.kickoffDate,
            otherHomeName: match.homeTeam.name,
            otherAwayName: match.awayTeam.name
        )
    }
}
