import Foundation

/// A football team as referenced by the provider.
struct Team: Identifiable, Hashable {
    let id: Int
    let name: String
    /// Three-letter display code used in badges when no logo is available.
    let code: String
    let logoURL: URL?

    init(id: Int, name: String, code: String, logoURL: URL? = nil) {
        self.id = id
        self.name = name
        self.code = code
        self.logoURL = logoURL
    }
}

/// A player as referenced by provider lineup data.
struct Player: Identifiable, Hashable {
    let id: Int
    let name: String
    let shirtNumber: Int?
    let position: PlayerPosition
    /// Pitch slot from the provider grid ("row:col"), nil for bench players
    /// and providers that do not publish geometry.
    let grid: GridPosition?

    init(id: Int, name: String, shirtNumber: Int?, position: PlayerPosition, grid: GridPosition? = nil) {
        self.id = id
        self.name = name
        self.shirtNumber = shirtNumber
        self.position = position
        self.grid = grid
    }
}

/// Normalized lineup geometry shared by both providers: rows count from the
/// GK line (row 1) outward, columns increase from the team's own left to its
/// right — the direction API-Football documents and Highlightly's grouped
/// lines already follow.
struct GridPosition: Hashable, Sendable {
    let row: Int
    let col: Int

    init(row: Int, col: Int) {
        self.row = row
        self.col = col
    }

    /// Parses the API-Football grid string ("3:2"). Anything malformed —
    /// including the nulls a provider sends for bench players — is nil.
    init?(parsing text: String?) {
        guard let text else { return nil }
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2, let row = Int(parts[0]), let col = Int(parts[1]),
              row >= 1, col >= 1
        else { return nil }
        self.row = row
        self.col = col
    }
}

enum PlayerPosition: String, Hashable {
    case goalkeeper = "G"
    case defender = "D"
    case midfielder = "M"
    case forward = "F"
}

/// One side of a fixture.
enum TeamSide: String, Codable, Hashable, CaseIterable {
    case home
    case away
}

/// Team reference used by personal observations.
/// `.both` is the neutral default when the observation is about the game overall.
enum ObservedTeam: String, Codable, Hashable, CaseIterable {
    case both
    case home
    case away
}
