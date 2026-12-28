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

    init(id: Int, name: String, shirtNumber: Int?, position: PlayerPosition) {
        self.id = id
        self.name = name
        self.shirtNumber = shirtNumber
        self.position = position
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
