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
    /// per user per (provider, fixture).
    func journal(forFixtureId fixtureId: Int) async throws -> MatchJournal?

    /// Provider-pinned lookup: fixture ids repeat across providers, so a
    /// journal for a fixture discovered from one provider must be looked up
    /// with that same provider. Also answers when the fixture is addressed
    /// through a linked reference stored on the journal.
    func journal(forFixtureId fixtureId: Int, provider: MatchDataProviderID) async throws -> MatchJournal?

    /// Lookup by match identity for the cross-provider case: the exact
    /// (provider, fixture) key first, then — only on a miss — the one
    /// journal whose stored snapshot proves to be the same real match
    /// (`MatchIdentity`). Exactly one match links (the new address is
    /// stored on the journal); zero returns nil; several is ambiguous and
    /// returns nil without touching anything.
    func journal(matching match: FootballMatch) async throws -> MatchJournal?

    /// Returns the existing journal when present, otherwise creates one and
    /// persists the match snapshot info with it.
    @discardableResult
    func startAnalysis(for match: FootballMatch) async throws -> MatchJournal

    /// Updates the denormalized match info (status, score, venue) stored on an
    /// existing journal row so My Journal reflects the latest provider data.
    /// Creates the journal when the fixture has none yet.
    func refreshSnapshot(for match: FootballMatch) async throws -> MatchJournal

    func addNote(_ note: MatchNote) async throws
    func addSnapshot(_ snapshot: TacticalSnapshot) async throws

    func updatePhase(_ phase: AnalysisPhase, for journalId: UUID) async throws
    func markCompleted(journalId: UUID) async throws
    /// Reopen a completed analysis for editing; completed analyses stay editable.
    func reopen(journalId: UUID) async throws

    /// Soft-deletes. The row is hidden locally and its tombstone is pushed;
    /// cloud children of a deleted journal stay intact — deleting a journal
    /// never cascades deletions to notes/snapshots.
    func deleteJournal(id: UUID) async throws
    func deleteNote(id: UUID) async throws
    func deleteSnapshot(id: UUID) async throws

    /// Explicit restores. Clearing a tombstone is only ever done through
    /// these calls — an ordinary edit can never resurrect a deleted row.
    func restoreJournal(id: UUID) async throws
    func restoreNote(id: UUID) async throws
    func restoreSnapshot(id: UUID) async throws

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
    /// Two journals already exist for one real match and the identity-based
    /// lookup cannot pick between them: nothing links, nothing is created,
    /// and the caller reports the case instead of opening a third journal.
    case duplicateJournalsForMatch
}

extension JournalRepository {
    func journal(forFixtureId fixtureId: Int, provider: MatchDataProviderID) async throws -> MatchJournal? {
        try await journal(forFixtureId: fixtureId)
    }

    /// Default: exact lookup only, no identity linking. The local store
    /// overrides this with the full cross-provider link rule.
    func journal(matching match: FootballMatch) async throws -> MatchJournal? {
        try await journal(
            forFixtureId: match.providerFixtureId, provider: match.provider)
    }
}
