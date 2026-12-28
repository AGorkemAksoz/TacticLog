import Foundation

/// Central registry of competitions the app queries from the provider.
/// League ids are the API-Football ids verified against the live provider
/// (Premier League 39, Süper Lig 203, UCL 2) and double as domain
/// `Competition.id`, keeping provider and app identity in one place.
/// Everything provider-specific (ids, seasons, date windows) lives here.
enum CompetitionConfig {
    struct Entry: Hashable {
        let providerLeagueID: Int
        let name: String
        let country: String

        var competition: Competition {
            Competition(id: providerLeagueID, name: name, country: country)
        }
    }

    /// The three MVP competitions, in display order.
    static let enabled: [Entry] = [
        Entry(providerLeagueID: 203, name: "Süper Lig", country: "Türkiye"),
        Entry(providerLeagueID: 39, name: "Premier League", country: "England"),
        Entry(providerLeagueID: 2, name: "Champions League", country: "Europe"),
    ]

    static func entry(forID id: Int) -> Entry? {
        enabled.first { $0.providerLeagueID == id }
    }

    /// European-season convention: a season is identified by its starting
    /// year (July 2026 → season 2026 covers 2026/27). Used for the
    /// archived-season path (`league` + `season`, free plan: 2022–2024);
    /// current-season fixture discovery is date-based instead.
    static func seasonYear(for date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> Int {
        let components = calendar.dateComponents([.year, .month], from: date)
        guard let year = components.year, let month = components.month else {
            return Calendar(identifier: .gregorian).component(.year, from: Date())
        }
        return month >= 7 ? year : year - 1
    }

    /// Default fixture window when the caller supplies no dates: the next
    /// week, which is what the Matches tab shows.
    static let defaultHorizonDays = 7
}
