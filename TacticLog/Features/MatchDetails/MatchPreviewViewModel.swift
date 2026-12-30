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

    /// Live refresh cadence. The proxy caches live fixture answers for 300 s
    /// for every user, so polling faster cannot yield newer data — five
    /// minutes is the honest floor and keeps the shared quota intact.
    static let livePollInterval: TimeInterval = 300

    private(set) var match: FootballMatch
    private(set) var lineups: MatchLineups?
    /// Lineups requested but not delivered because the request failed —
    /// distinct from "not announced yet", which is a successful empty answer.
    private(set) var lineupsLoadFailed = false
    /// The fixture refresh itself failed, so the match state on screen is
    /// stale. The view must say so: silence plus an Updated stamp would
    /// claim data that never arrived.
    private(set) var matchLoadFailed = false
    /// When the provider data on screen was last known-good; drives the
    /// subtle "Updated HH:mm" marker.
    private(set) var lastUpdated: Date?
    private(set) var notes: [MatchNote] = []
    private(set) var journal: MatchJournal?
    private(set) var isLoading = false
    var isStartingAnalysis = false
    /// Message shown when tapping the CTA could not create/open a journal;
    /// nil once a later attempt succeeds.
    private(set) var startAnalysisError: String?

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

    /// Whether the screen should keep refreshing itself: only while the
    /// fixture is actually in play (see `MatchPreviewViewModel.livePollInterval`).
    var shouldPollForUpdates: Bool { match.status.isLive }

    /// Load (or re-load) provider data for this fixture. A successful match
    /// fetch replaces the displayed state — status, score, venue — and keeps
    /// the stored journal snapshot current so My Journal renders the result
    /// later without another provider call.
    func load() async {
        isLoading = true
        defer { isLoading = false }
        async let matchTask: Result<FootballMatch?, any Error> = .init(catching: {
            try await provider.match(fixtureID: match.providerFixtureId, provider: match.provider)
        })
        async let lineupsTask: Result<MatchLineups?, any Error> = .init(catching: {
            try await provider.lineups(fixtureID: match.providerFixtureId, provider: match.provider)
        })
        async let journalTask = try? journalRepository.journal(matching: match)
        let matchOutcome = await matchTask
        let refreshedMatch = try? matchOutcome.get()
        // A thrown fetch means the state on screen is stale; a successful
        // answer of nil (fixture gone upstream) is also not fresh data.
        matchLoadFailed = refreshedMatch == nil
        let lineupsOutcome = await lineupsTask
        let loadedJournal = await journalTask ?? nil

        if let refreshedMatch {
            match = refreshedMatch
            // Only an existing journal gets its snapshot refreshed; browsing
            // a match must never create one by accident.
            if loadedJournal != nil {
                try? await journalRepository.refreshSnapshot(for: refreshedMatch)
            }
        }
        switch lineupsOutcome {
        case .success(let loaded):
            lineups = loaded
            lineupsLoadFailed = false
        case .failure:
            lineupsLoadFailed = true
        }
        journal = loadedJournal
        if let loadedJournal {
            notes = (try? await journalRepository.notes(journalId: loadedJournal.id)) ?? []
        }
        // Only fresh fixture data earns the stamp; a failed refresh keeps
        // the previous marker (or none) because nothing on screen moved.
        if refreshedMatch != nil {
            lastUpdated = .now
        }
    }

    /// Creates (or returns the existing) journal entry; never duplicates.
    /// On failure the error is surfaced (`startAnalysisError`) so the CTA
    /// can say so instead of opening a room without a journal.
    func startAnalysis() async -> MatchJournal? {
        isStartingAnalysis = true
        defer { isStartingAnalysis = false }
        do {
            let created = try await journalRepository.startAnalysis(for: match)
            journal = created
            startAnalysisError = nil
            return created
        } catch JournalRepositoryError.duplicateJournalsForMatch {
            // Two journals already exist for this real match; linking
            // refuses to pick one or add a third, so say so plainly.
            startAnalysisError = "Two analyses already exist for this match. Open one from My Journal."
            return nil
        } catch {
            startAnalysisError = "Could not start the analysis. Please try again."
            return nil
        }
    }
}
