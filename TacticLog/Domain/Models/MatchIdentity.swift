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
/// the same competition id, the same kickoff instant and both team names
/// are equal after trimming, case-folding and collapsing whitespace runs.
enum MatchIdentity {

    /// Canonical name form for comparison: trimmed, inner whitespace runs
    /// collapsed to one space, case-folded.
    static func normalizedName(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .folding(options: .caseInsensitive, locale: nil)
    }

    /// The link rule itself. A missing competition id on either side (rows
    /// written before snapshots stored one) makes the identity unverifiable
    /// and therefore never links.
    static func isSameMatch(
        leagueId: Int?,
        kickoff: Date,
        homeName: String,
        awayName: String,
        otherLeagueId: Int?,
        otherKickoff: Date,
        otherHomeName: String,
        otherAwayName: String
    ) -> Bool {
        guard let leagueId, let otherLeagueId, leagueId == otherLeagueId else { return false }
        guard kickoff == otherKickoff else { return false }
        return normalizedName(homeName) == normalizedName(otherHomeName)
            && normalizedName(awayName) == normalizedName(otherAwayName)
    }

    /// Stored journal snapshot versus a freshly served match.
    static func isSameMatch(_ snapshot: MatchSnapshotInfo, _ match: FootballMatch) -> Bool {
        isSameMatch(
            leagueId: snapshot.competitionID,
            kickoff: snapshot.kickoffDate,
            homeName: snapshot.homeTeamName,
            awayName: snapshot.awayTeamName,
            otherLeagueId: match.competition.id,
            otherKickoff: match.kickoffDate,
            otherHomeName: match.homeTeam.name,
            otherAwayName: match.awayTeam.name
        )
    }
}
