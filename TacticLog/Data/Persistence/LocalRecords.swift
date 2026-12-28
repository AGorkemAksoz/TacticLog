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

    init(
        id: UUID,
        userId: UUID,
        fixtureId: Int,
        analysisStatusRaw: String,
        currentPhaseRaw: String,
        createdAt: Date,
        updatedAt: Date,
        matchSnapshotData: Data
    ) {
        self.id = id
        self.userId = userId
        self.fixtureId = fixtureId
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
    var categoryRaw: String
    var tagsRaw: [String]
    var teamRefRaw: String
    var playerRefData: Data?
    var content: String
    var createdAt: Date
    var journal: JournalRecord?

    init(
        id: UUID,
        minute: Int?,
        categoryRaw: String,
        tagsRaw: [String],
        teamRefRaw: String,
        playerRefData: Data?,
        content: String,
        createdAt: Date
    ) {
        self.id = id
        self.minute = minute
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
    var phaseRaw: String
    /// JSON-encoded `SnapshotPayload`.
    var payloadData: Data
    var note: String?
    var createdAt: Date
    var journal: JournalRecord?

    init(
        id: UUID,
        teamSideRaw: String,
        minute: Int?,
        phaseRaw: String,
        payloadData: Data,
        note: String?,
        createdAt: Date
    ) {
        self.id = id
        self.teamSideRaw = teamSideRaw
        self.minute = minute
        self.phaseRaw = phaseRaw
        self.payloadData = payloadData
        self.note = note
        self.createdAt = createdAt
    }
}

/// Denormalized provider-match info stored with a journal entry.
struct MatchSnapshotInfo: Codable, Hashable {
    let fixtureId: Int
    let homeTeamName: String
    let homeTeamCode: String
    let awayTeamName: String
    let awayTeamCode: String
    let competitionName: String
    let kickoffDate: Date
}
