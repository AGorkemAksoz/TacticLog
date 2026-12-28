import Foundation

/// Filter state and loaded fixtures for the Matches tab.
@MainActor
@Observable
final class MatchesViewModel {
    enum StatusFilter: String, CaseIterable, Identifiable {
        case upcoming = "Upcoming"
        case live = "Live"
        case finished = "Finished"

        var id: String { rawValue }
    }

    private(set) var matches: [FootballMatch] = []
    private(set) var journalsByFixture: [Int: MatchJournal] = [:]
    private(set) var isLoading = false
    var errorMessage: String?

    var statusFilter: StatusFilter = .live {
        didSet { Task { await load() } }
    }
    var competitionFilter: Int?
    var searchText = ""
    var selectedDate = Date.now {
        didSet {
            if oldValue != selectedDate { Task { await load() } }
        }
    }

    private let provider: any MatchProviding
    private let journalRepository: any JournalRepository
    private var hasLoadedOnce = false

    init(provider: any MatchProviding, journalRepository: any JournalRepository) {
        self.provider = provider
        self.journalRepository = journalRepository
    }

    var visibleMatches: [FootballMatch] {
        matches.filter { match in
            guard matchesStatusFilter(match) else { return false }
            if let competitionFilter, match.competition.id != competitionFilter { return false }
            if !searchText.isEmpty {
                let needle = searchText.lowercased()
                let haystack = "\(match.homeTeam.name) \(match.awayTeam.name) \(match.competition.name)"
                    .lowercased()
                guard haystack.contains(needle) else { return false }
            }
            return true
        }
    }

    var liveCount: Int {
        matches.filter { $0.status.isLive }.count
    }

    func journal(for match: FootballMatch) -> MatchJournal? {
        journalsByFixture[match.providerFixtureId]
    }

    func analysisState(for match: FootballMatch) -> TLAnalysisBadge.State {
        guard let journal = journal(for: match) else { return .none }
        return journal.analysisStatus == .completed ? .completed : .inProgress
    }

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            // Day-scoped, provider-side date query (see RemoteMatchProvider
            // for why date-based discovery is the free-plan-compatible path).
            let calendar = Calendar.current
            let dayStart = calendar.startOfDay(for: selectedDate)
            let dayEnd = calendar.date(bySettingHour: 23, minute: 59, second: 59, of: dayStart) ?? dayStart
            async let fetchedMatches = provider.matches(
                competitionID: nil, from: dayStart, to: dayEnd)
            async let entries = journalRepository.allEntries()
            matches = try await fetchedMatches
            journalsByFixture = Dictionary(
                uniqueKeysWithValues: try await entries.map { ($0.matchInfo.fixtureId, $0.journal) }
            )
            hasLoadedOnce = true
        } catch {
            errorMessage = "Could not load matches. Please try again."
        }
    }

    private func matchesStatusFilter(_ match: FootballMatch) -> Bool {
        switch statusFilter {
        case .upcoming:
            if case .scheduled = match.status { return true }
            if case .postponed = match.status { return true }
            return false
        case .live:
            return match.status.isLive
        case .finished:
            return match.status.isFinished
        }
    }

    var didLoadOnce: Bool { hasLoadedOnce }
}
