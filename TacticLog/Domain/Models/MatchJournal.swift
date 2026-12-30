import Foundation

/// Lifecycle status of the user's personal analysis of a fixture.
enum AnalysisStatus: String, Codable {
    case inProgress = "in_progress"
    case completed
}

/// Where the user currently is in their personal analysis workflow.
/// Phases do not have to be completed sequentially: a finished fixture can
/// be analyzed retrospectively starting from any phase.
enum AnalysisPhase: String, Codable, CaseIterable, Identifiable {
    case preMatch = "pre_match"
    case firstHalf = "first_half"
    case halfTimeReview = "half_time_review"
    case secondHalf = "second_half"
    case postMatch = "post_match"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .preMatch: "Pre-Match"
        case .firstHalf: "First Half"
        case .halfTimeReview: "Half-Time Review"
        case .secondHalf: "Second Half"
        case .postMatch: "Post-Match"
        }
    }

    /// Sequential index used by the analysis-progress indicator.
    var orderIndex: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// The user's personal journal entry for one fixture.
/// One entry per user per fixture; starting an analysis twice must not
/// create duplicates (enforced by unique constraint in the database and
/// by the repository locally).
struct MatchJournal: Identifiable, Hashable {
    let id: UUID
    let userId: UUID
    let fixtureId: Int
    /// Provider whose fixture-id space `fixtureId` belongs to; journals are
    /// unique per (user, provider, fixture).
    let provider: MatchDataProviderID
    var analysisStatus: AnalysisStatus
    var currentPhase: AnalysisPhase
    let createdAt: Date
    var updatedAt: Date
    /// Additional (provider, fixture) addresses confirmed to be this same
    /// real match by `MatchIdentity`. Written only by cross-provider
    /// linking; empty on every journal created before it was linked.
    var linkedRefs: [FixtureRef]

    init(
        id: UUID = UUID(),
        userId: UUID,
        fixtureId: Int,
        provider: MatchDataProviderID = .apiFootball,
        analysisStatus: AnalysisStatus = .inProgress,
        currentPhase: AnalysisPhase = .preMatch,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        linkedRefs: [FixtureRef] = []
    ) {
        self.id = id
        self.userId = userId
        self.fixtureId = fixtureId
        self.provider = provider
        self.analysisStatus = analysisStatus
        self.currentPhase = currentPhase
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.linkedRefs = linkedRefs
    }
}
