import Foundation

// MARK: - API-Football v3 wire DTOs
//
// Mirrors the verified v3.9.3 response shapes. Every field is optional: the
// provider legitimately returns nulls (pre-match scores, missing lineups,
// unavailable venues), and a malformed payload must degrade to missing data
// rather than a crash. Mappers, not these types, make domain decisions.

/// One entry of `/leagues`: `{ league, country, seasons[] }`.
struct APIFootballLeagueDTO: Decodable {
    struct League: Decodable {
        let id: Int?
        let name: String?
        let type: String?
        let logo: String?
    }
    struct Country: Decodable {
        let name: String?
        let code: String?
        let flag: String?
    }
    struct Season: Decodable {
        struct Coverage: Decodable {
            struct Fixtures: Decodable {
                let events: Bool?
                let lineups: Bool?
            }
            let fixtures: Fixtures?
        }
        let year: Int?
        let current: Bool?
        let coverage: Coverage?
    }

    let league: League?
    let country: Country?
    let seasons: [Season]?
}

/// One entry of `/fixtures` (list or `?id=` detail). The detail response
/// additionally embeds `events`, `lineups`, `statistics` and `players`;
/// list responses simply omit those keys.
struct APIFootballFixtureDTO: Decodable {
    struct Core: Decodable {
        struct Status: Decodable {
            let short: String?
            let long: String?
            let elapsed: Int?
            let extra: Int?
        }
        struct Venue: Decodable {
            let name: String?
            let city: String?
        }
        let id: Int?
        let status: Status?
        let date: String?
        let venue: Venue?
        let round: String?
    }
    struct League: Decodable {
        let id: Int?
        let name: String?
        let country: String?
        let season: Int?
        let logo: String?
        let round: String?
    }
    struct TeamRef: Decodable {
        let id: Int?
        let name: String?
        let logo: String?
    }
    struct Teams: Decodable {
        let home: TeamRef?
        let away: TeamRef?
    }
    struct Goals: Decodable {
        let home: Int?
        let away: Int?
    }
    struct Score: Decodable {
        struct Side: Decodable {
            let home: Int?
            let away: Int?
        }
        let halftime: Side?
        let fulltime: Side?
    }

    let fixture: Core?
    let league: League?
    let teams: Teams?
    let goals: Goals?
    let score: Score?
    let events: [APIFootballEventDTO]?
    let lineups: [APIFootballLineupDTO]?
}

/// One entry of `/fixtures/lineups` (and the `lineups` block of a detail).
struct APIFootballLineupDTO: Decodable {
    struct TeamRef: Decodable {
        let id: Int?
        let name: String?
        let logo: String?
    }
    struct PlayerEntry: Decodable {
        /// Wire shapes seen in the wild: API-Football sends `pos` + `grid`
        /// (grid null on the bench); the Edge Function's HL-normalized rows —
        /// and every pre-M3 cache entry — use `position` with no grid. Both
        /// decode here so old cached payloads keep working.
        struct PlayerRef: Decodable {
            let id: Int?
            let name: String?
            let position: String?
            let pos: String?
            let grid: String?
            let number: Int?
        }
        let player: PlayerRef?
    }

    let team: TeamRef?
    let formation: String?
    let startXI: [PlayerEntry]?
    let substitutes: [PlayerEntry]?
}

/// One entry of `/fixtures/events` (and the `events` block of a detail).
struct APIFootballEventDTO: Decodable {
    struct Time: Decodable {
        let elapsed: Int?
        let extra: Int?
    }
    struct TeamRef: Decodable {
        let id: Int?
        let name: String?
    }
    struct PlayerRef: Decodable {
        let id: Int?
        let name: String?
        let type: String?
    }
    /// Goals: the assisting player. Substitutions: the player leaving the
    /// pitch (API-Football reuses this field instead of a dedicated one).
    struct AssistRef: Decodable {
        let id: Int?
        let name: String?
    }

    let time: Time?
    let team: TeamRef?
    let player: PlayerRef?
    let assist: AssistRef?
    let type: String?
    let detail: String?
    let comments: String?
}
