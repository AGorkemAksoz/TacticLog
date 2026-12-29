import Foundation

/// Loads provider data for one fixture and mirrors the user's analysis
/// state to drive the three CTA states from the design:
/// Start Analysis / Continue Analysis / View Analysis.
@MainActor
@Observable
final class MatchPreviewViewModel {
    enum ActionState {
        case none          // no analysis yet → "Start Analysis"
        case inProgress    // → "Continue Analysis"
        case completed     // → "View Analysis"

        var buttonTitle: String {
            switch self {
            case .none: "Start Analysis"
            case .inProgress: "Continue Analysis"
            case .completed: "View Analysis"
            }
        }

        var footerHint: String {
            switch self {
            case .none: "Starting an analysis adds this match to My Journal."
            case .inProgress, .completed: "Saved match? Tap to continue in your journal."
            }
        }
    }

    private(set) var match: FootballMatch
    private(set) var lineups: MatchLineups?
    private(set) var notes: [MatchNote] = []
    private(set) var journal: MatchJournal?
    private(set) var isLoading = false
    var isStartingAnalysis = false

    private let provider: any MatchProviding
    private let journalRepository: any JournalRepository

    init(match: FootballMatch, provider: any MatchProviding, journalRepository: any JournalRepository) {
        self.match = match
        self.provider = provider
        self.journalRepository = journalRepository
    }

    var actionState: ActionState {
        guard let journal else { return .none }
        return journal.analysisStatus == .completed ? .completed : .inProgress
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        async let lineupsTask = try? provider.lineups(fixtureID: match.providerFixtureId, provider: match.provider)
        async let journalTask = try? journalRepository.journal(
            forFixtureId: match.providerFixtureId, provider: match.provider
        )
        let loadedLineups = await lineupsTask
        let loadedJournal = await journalTask
        self.lineups = loadedLineups
        self.journal = loadedJournal
        if let loadedJournal {
            notes = (try? await journalRepository.notes(journalId: loadedJournal.id)) ?? []
        }
    }

    /// Creates (or returns the existing) journal entry; never duplicates.
    func startAnalysis() async -> MatchJournal? {
        isStartingAnalysis = true
        defer { isStartingAnalysis = false }
        let created = try? await journalRepository.startAnalysis(for: match)
        journal = created
        return created
    }
}
