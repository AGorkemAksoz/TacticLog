import Foundation
import SwiftData

/// SwiftData local records for guest-mode (and later cached cloud) storage.
/// Postgres/Supabase becomes the source of truth in Milestone 2; these
/// records keep user data on-device so editing never depends on the network.
///
/// Fixture information is denormalized as a JSON snapshot of the provider
/// match at the time the analysis started, so journal rows keep rendering
/// correctly when provider data becomes unavailable.

@Model
final class JournalRecord {
    @Attribute(.unique) var id: UUID
    var userId: UUID
    var fixtureId: Int
    /// Provider whose fixture-id space `fixtureId` belongs to. Fixture ids
    /// are only unique per provider, so uniqueness — locally and in
    /// `match_journals` — is (user, provider, fixture). Default-valued for
    /// lightweight migration of pre-fallback stores.
    var providerRaw: String = MatchDataProviderID.apiFootball.rawValue
    /// Extra `FixtureRef.storageKey` values confirmed to name this same
    /// real match on another provider. Default-valued so pre-linking rows
    /// migrate and open unchanged.
    var linkedRefsRaw: [String] = []
    var analysisStatusRaw: String
    var currentPhaseRaw: String
    var createdAt: Date
    var updatedAt: Date
    /// JSON-encoded `MatchSnapshotInfo` (teams, competition, kickoff, status).
    var matchSnapshotData: Data
    @Relationship(deleteRule: .cascade, inverse: \NoteRecord.journal)
    var notes: [NoteRecord] = []
    @Relationship(deleteRule: .cascade, inverse: \SnapshotRecord.journal)
    var snapshots: [SnapshotRecord] = []
    @Relationship(deleteRule: .cascade, inverse: \HalfTimeReviewRecord.journal)
    var halfTimeReviews: [HalfTimeReviewRecord] = []
    @Relationship(deleteRule: .cascade, inverse: \PostMatchReviewRecord.journal)
    var postMatchReviews: [PostMatchReviewRecord] = []

    // Sync bookkeeping (see SyncStatusStorable / SyncingJournalRepository).
    var syncStateRaw: String = SyncState.pending.rawValue
    var syncAttempts: Int = 0
    var lastSyncError: String?
    /// Exact server `updated_at` text of the version the cloud last
    /// accepted; `baseRevision` beside it is the concurrency token.
    var baseVersion: String?
    var baseRevision: Int?
    var nextRetryAt: Date?
    /// Soft-delete tombstone (`nil` = active). Set only by an explicit
    /// delete; the row stays stored until its tombstone is pushed.
    var deletedAt: Date?
    /// An explicit restore is queued: the next push may clear a remote
    /// tombstone. Ordinary updates never resurrect deleted rows.
    var pendingReactivation = false
    /// JSON-encoded remote row values captured when a revision conflict was
    /// detected; the record keeps its local content until explicit resolution.
    var conflictTheirsJSON: String?
    /// When the conflict was detected.
    var conflictDetectedAt: Date?

    init(
        id: UUID,
        userId: UUID,
        fixtureId: Int,
        providerRaw: String = MatchDataProviderID.apiFootball.rawValue,
        analysisStatusRaw: String,
        currentPhaseRaw: String,
        createdAt: Date,
        updatedAt: Date,
        matchSnapshotData: Data
    ) {
        self.id = id
        self.userId = userId
        self.fixtureId = fixtureId
        self.providerRaw = providerRaw
        self.analysisStatusRaw = analysisStatusRaw
        self.currentPhaseRaw = currentPhaseRaw
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.matchSnapshotData = matchSnapshotData
    }
}

@Model
final class NoteRecord {
    @Attribute(.unique) var id: UUID
    var minute: Int?
    /// Stoppage/extra minutes so entries can represent 45+3 / 90+5
    /// (mirrors the `added_time` column).
    var addedTime: Int?
    var categoryRaw: String
    var tagsRaw: [String]
    var teamRefRaw: String
    var playerRefData: Data?
    var content: String
    var createdAt: Date
    var updatedAt: Date = Date()
    var journal: JournalRecord?

    // Sync bookkeeping (see SyncStatusStorable / SyncingJournalRepository).
    var syncStateRaw: String = SyncState.pending.rawValue
    var syncAttempts: Int = 0
    var lastSyncError: String?
    var baseVersion: String?
    var baseRevision: Int?
    var nextRetryAt: Date?
    /// Soft-delete tombstone (`nil` = active). Set only by an explicit
    /// delete; the row stays stored until its tombstone is pushed.
    var deletedAt: Date?
    /// An explicit restore is queued: the next push may clear a remote
    /// tombstone. Ordinary updates never resurrect deleted rows.
    var pendingReactivation = false
    /// JSON-encoded remote row values captured when a revision conflict was
    /// detected; the record keeps its local content until explicit resolution.
    var conflictTheirsJSON: String?
    /// When the conflict was detected.
    var conflictDetectedAt: Date?

    init(
        id: UUID,
        minute: Int?,
        addedTime: Int? = nil,
        categoryRaw: String,
        tagsRaw: [String],
        teamRefRaw: String,
        playerRefData: Data?,
        content: String,
        createdAt: Date
    ) {
        self.id = id
        self.minute = minute
        self.addedTime = addedTime
        self.categoryRaw = categoryRaw
        self.tagsRaw = tagsRaw
        self.teamRefRaw = teamRefRaw
        self.playerRefData = playerRefData
        self.content = content
        self.createdAt = createdAt
    }
}

@Model
final class SnapshotRecord {
    @Attribute(.unique) var id: UUID
    var teamSideRaw: String
    var minute: Int?
    /// Stoppage/extra minutes (mirrors the `added_time` column).
    var addedTime: Int?
    var phaseRaw: String
    /// JSON-encoded `SnapshotPayload`.
    var payloadData: Data
    var note: String?
    var createdAt: Date
    var updatedAt: Date = Date()
    var journal: JournalRecord?

    // Sync bookkeeping (see SyncStatusStorable / SyncingJournalRepository).
    var syncStateRaw: String = SyncState.pending.rawValue
    var syncAttempts: Int = 0
    var lastSyncError: String?
    var baseVersion: String?
    var baseRevision: Int?
    var nextRetryAt: Date?
    /// Soft-delete tombstone (`nil` = active). Set only by an explicit
    /// delete; the row stays stored until its tombstone is pushed.
    var deletedAt: Date?
    /// An explicit restore is queued: the next push may clear a remote
    /// tombstone. Ordinary updates never resurrect deleted rows.
    var pendingReactivation = false
    /// JSON-encoded remote row values captured when a revision conflict was
    /// detected; the record keeps its local content until explicit resolution.
    var conflictTheirsJSON: String?
    /// When the conflict was detected.
    var conflictDetectedAt: Date?

    init(
        id: UUID,
        teamSideRaw: String,
        minute: Int?,
        addedTime: Int? = nil,
        phaseRaw: String,
        payloadData: Data,
        note: String?,
        createdAt: Date
    ) {
        self.id = id
        self.teamSideRaw = teamSideRaw
        self.minute = minute
        self.addedTime = addedTime
        self.phaseRaw = phaseRaw
        self.payloadData = payloadData
        self.note = note
        self.createdAt = createdAt
    }
}

/// Denormalized provider-match info stored with a journal entry.
/// The optional trailing fields were added when My Journal grew a real
/// result display; rows written before them still decode (all nil).
struct MatchSnapshotInfo: Codable, Hashable {
    let fixtureId: Int
    let homeTeamName: String
    let homeTeamCode: String
    let awayTeamName: String
    let awayTeamCode: String
    let competitionName: String
    let kickoffDate: Date
    /// Provider that served the snapshot; nil on entries written before
    /// the Highlightly fallback existed (they are all API-Football).
    var provider: MatchDataProviderID?
    /// Match state captured from the provider (`MatchStatus.snapshotRawValue`).
    var statusRaw: String?
    /// Current or final score; nil while unknown (pre-match or old rows).
    var homeScore: Int?
    var awayScore: Int?
    var venue: String?
    /// Provider league id (the domain `Competition.id`).
    var competitionID: Int?
    /// Provider team ids and logo URLs. Identity, not just names: results
    /// render with real badges offline, and a journal stays re-linkable to
    /// its teams even when a provider changes how it spells a name.
    var homeTeamID: Int?
    var awayTeamID: Int?
    var homeTeamLogo: URL?
    var awayTeamLogo: URL?

    /// Score label for journal cards: "2 - 1" once known, "– –" otherwise.
    var scoreDisplay: String {
        guard let homeScore, let awayScore else { return "– –" }
        return "\(homeScore) - \(awayScore)"
    }

    init(
        fixtureId: Int,
        homeTeamName: String,
        homeTeamCode: String,
        awayTeamName: String,
        awayTeamCode: String,
        competitionName: String,
        kickoffDate: Date,
        provider: MatchDataProviderID? = nil,
        statusRaw: String? = nil,
        homeScore: Int? = nil,
        awayScore: Int? = nil,
        venue: String? = nil,
        competitionID: Int? = nil,
        homeTeamID: Int? = nil,
        awayTeamID: Int? = nil,
        homeTeamLogo: URL? = nil,
        awayTeamLogo: URL? = nil
    ) {
        self.fixtureId = fixtureId
        self.homeTeamName = homeTeamName
        self.homeTeamCode = homeTeamCode
        self.awayTeamName = awayTeamName
        self.awayTeamCode = awayTeamCode
        self.competitionName = competitionName
        self.kickoffDate = kickoffDate
        self.provider = provider
        self.statusRaw = statusRaw
        self.homeScore = homeScore
        self.awayScore = awayScore
        self.venue = venue
        self.competitionID = competitionID
        self.homeTeamID = homeTeamID
        self.awayTeamID = awayTeamID
        self.homeTeamLogo = homeTeamLogo
        self.awayTeamLogo = awayTeamLogo
    }

    /// Captures everything My Journal needs to render this fixture without
    /// provider access, including current state so later refreshes can
    /// update the stored row.
    init(match: FootballMatch) {
        self.init(
            fixtureId: match.providerFixtureId,
            homeTeamName: match.homeTeam.name,
            homeTeamCode: match.homeTeam.code,
            awayTeamName: match.awayTeam.name,
            awayTeamCode: match.awayTeam.code,
            competitionName: match.competition.name,
            kickoffDate: match.kickoffDate,
            provider: match.provider,
            statusRaw: match.status.snapshotRawValue,
            homeScore: match.score?.home,
            awayScore: match.score?.away,
            venue: match.venue,
            competitionID: match.competition.id,
            homeTeamID: match.homeTeam.id,
            awayTeamID: match.awayTeam.id,
            homeTeamLogo: match.homeTeam.logoURL,
            awayTeamLogo: match.awayTeam.logoURL
        )
    }
}

// MARK: - Reviews
//
// Half-time and post-match reviews are one-per-journal (UNIQUE journal_id
// server-side). The review editing UI arrives in M3; the records exist now
// so the sync engine round-trips them from the first cloud pass. JSON
// payloads mirror the Postgres jsonb columns exactly.

@Model
final class HalfTimeReviewRecord {
    @Attribute(.unique) var id: UUID
    /// JSON-encoded assessment objects (may be absent).
    var homeAssessmentData: Data?
    var awayAssessmentData: Data?
    /// JSON-encoded [String] arrays.
    var problemsData: Data
    var expectationsData: Data
    var createdAt: Date
    var updatedAt: Date = Date()
    var journal: JournalRecord?

    // Sync bookkeeping (see SyncStatusStorable / SyncingJournalRepository).
    var syncStateRaw: String = SyncState.pending.rawValue
    var syncAttempts: Int = 0
    var lastSyncError: String?
    var baseVersion: String?
    var baseRevision: Int?
    var nextRetryAt: Date?
    /// Soft-delete tombstone (`nil` = active). Set only by an explicit
    /// delete; the row stays stored until its tombstone is pushed.
    var deletedAt: Date?
    /// An explicit restore is queued: the next push may clear a remote
    /// tombstone. Ordinary updates never resurrect deleted rows.
    var pendingReactivation = false
    /// JSON-encoded remote row values captured when a revision conflict was
    /// detected; the record keeps its local content until explicit resolution.
    var conflictTheirsJSON: String?
    /// When the conflict was detected.
    var conflictDetectedAt: Date?

    init(
        id: UUID,
        homeAssessmentData: Data?,
        awayAssessmentData: Data?,
        problemsData: Data,
        expectationsData: Data,
        createdAt: Date
    ) {
        self.id = id
        self.homeAssessmentData = homeAssessmentData
        self.awayAssessmentData = awayAssessmentData
        self.problemsData = problemsData
        self.expectationsData = expectationsData
        self.createdAt = createdAt
    }
}

@Model
final class PostMatchReviewRecord {
    @Attribute(.unique) var id: UUID
    var overview: String?
    /// JSON-encoded [UUID] arrays.
    var keySnapshotIdsData: Data
    var playerObservationsData: Data
    var finalAssessment: String?
    var completedAt: Date?
    var createdAt: Date
    var updatedAt: Date = Date()
    var journal: JournalRecord?

    // Sync bookkeeping (see SyncStatusStorable / SyncingJournalRepository).
    var syncStateRaw: String = SyncState.pending.rawValue
    var syncAttempts: Int = 0
    var lastSyncError: String?
    var baseVersion: String?
    var baseRevision: Int?
    var nextRetryAt: Date?
    /// Soft-delete tombstone (`nil` = active). Set only by an explicit
    /// delete; the row stays stored until its tombstone is pushed.
    var deletedAt: Date?
    /// An explicit restore is queued: the next push may clear a remote
    /// tombstone. Ordinary updates never resurrect deleted rows.
    var pendingReactivation = false
    /// JSON-encoded remote row values captured when a revision conflict was
    /// detected; the record keeps its local content until explicit resolution.
    var conflictTheirsJSON: String?
    /// When the conflict was detected.
    var conflictDetectedAt: Date?

    init(
        id: UUID,
        overview: String?,
        keySnapshotIdsData: Data,
        playerObservationsData: Data,
        finalAssessment: String?,
        completedAt: Date?,
        createdAt: Date
    ) {
        self.id = id
        self.overview = overview
        self.keySnapshotIdsData = keySnapshotIdsData
        self.playerObservationsData = playerObservationsData
        self.finalAssessment = finalAssessment
        self.completedAt = completedAt
        self.createdAt = createdAt
    }
}

extension JournalRecord: SyncStatusStorable {}
extension NoteRecord: SyncStatusStorable {}
extension SnapshotRecord: SyncStatusStorable {}
extension HalfTimeReviewRecord: SyncStatusStorable {}
extension PostMatchReviewRecord: SyncStatusStorable {}
