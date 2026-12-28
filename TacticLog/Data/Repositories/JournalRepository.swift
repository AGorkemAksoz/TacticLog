import Foundation

/// A journal row joined with the match snapshot it belongs to.
/// Used by My Journal where provider data may be stale or unavailable.
struct JournalEntry: Identifiable, Hashable {
    let journal: MatchJournal
    let matchInfo: MatchSnapshotInfo
    let noteCount: Int
    let snapshotCount: Int

    var id: UUID { journal.id }
}

/// Repository boundary for user-owned analysis data.
/// Guest mode persists locally (SwiftData); the Milestone 2 cloud repository
/// will keep this protocol unchanged and add Supabase sync behind it.
protocol JournalRepository: Sendable {
    /// Current identity. Guest mode returns a stable device-local UUID.
    var currentUserId: UUID { get async }

    /// Existing journal for a fixture, if any. Guarantees at most one entry
    /// per user per fixture.
    func journal(forFixtureId fixtureId: Int) async throws -> MatchJournal?

    /// Returns the existing journal when present, otherwise creates one and
    /// persists the match snapshot info with it.
    @discardableResult
    func startAnalysis(for match: FootballMatch) async throws -> MatchJournal

    func addNote(_ note: MatchNote) async throws
    func addSnapshot(_ snapshot: TacticalSnapshot) async throws

    func updatePhase(_ phase: AnalysisPhase, for journalId: UUID) async throws
    func markCompleted(journalId: UUID) async throws
    /// Reopen a completed analysis for editing; completed analyses stay editable.
    func reopen(journalId: UUID) async throws

    /// All journal entries, newest update first.
    func allEntries() async throws -> [JournalEntry]
    func notes(journalId: UUID) async throws -> [MatchNote]
    func snapshots(journalId: UUID) async throws -> [TacticalSnapshot]
    func snapshot(id: UUID) async throws -> TacticalSnapshot?
}

enum JournalRepositoryError: Error, Equatable {
    case journalNotFound(UUID)
    case encodingFailed
    case decodingFailed
}
