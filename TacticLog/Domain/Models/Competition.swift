import Foundation

/// A football competition supported by the app.
/// MVP competitions: Süper Lig, Premier League, UEFA Champions League.
struct Competition: Identifiable, Hashable {
    let id: Int
    let name: String
    let country: String
    let logoURL: URL?

    init(id: Int, name: String, country: String, logoURL: URL? = nil) {
        self.id = id
        self.name = name
        self.country = country
        self.logoURL = logoURL
    }
}
