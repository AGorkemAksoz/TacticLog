import Testing
import Foundation
import SwiftData
@testable import TacticLog

// MARK: - Test doubles

/// Cloud stand-in with a miniature remote store: rows are materialized
/// from insert/update payloads, carry server-managed revisions, and expose
/// helpers to simulate concurrent edits and deletes from another device.
/// Fetch pages are still scripted per table so pull behaviour is explicit.
actor FakeGateway: CloudSyncGateway {
    private(set) var insertCalls: [(table: CloudTable, id: UUID, values: [String: JSONValue])] = []
    private(set) var updateCalls: [(table: CloudTable, id: UUID, values: [String: JSONValue], base: Int?)] = []
    private(set) var fetchCalls: [(table: CloudTable, since: SyncCursor?)] = []
    private(set) var fetchRowCalls: [(table: CloudTable, id: UUID)] = []

    var insertError: (any Error)?
    var updateError: (any Error)?
    var fetchQueues: [CloudTable: [[CloudRow]]] = [:]
    private var rows: [CloudTable: [UUID: CloudRow]] = [:]
    private var versionCounter = 0

    private func nextVersion() -> String {
        versionCounter += 1
        return "ver-\(versionCounter)"
    }

    func fetch(table: CloudTable, since cursor: SyncCursor?, limit: Int) async throws -> [CloudRow] {
        fetchCalls.append((table, cursor))
        var queue = fetchQueues[table] ?? []
        guard !queue.isEmpty else { return [] }
        let page = queue.removeFirst()
        fetchQueues[table] = queue
        return page
    }

    func fetchRow(table: CloudTable, id: UUID) async throws -> CloudRow? {
        fetchRowCalls.append((table, id))
        return rows[table]?[id]
    }

    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult {
        insertCalls.append((table, id, values))
        if let insertError { throw insertError }
        if let stored = rows[table]?[id] {
            // Unique violation on the client UUID: report the real row.
            return .rejected(remote: stored)
        }
        let row = materialize(table: table, id: id, values: values, revision: 1, previous: nil)
        rows[table, default: [:]][id] = row
        return .applied(version: row.version, revision: row.revision)
    }

    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseRevision: Int?
    ) async throws -> CloudMutationResult {
        updateCalls.append((table, id, values, baseRevision))
        if let updateError { throw updateError }
        guard let stored = rows[table]?[id] else { return .rejected(remote: nil) }
        guard stored.revision == baseRevision else {
            return .rejected(remote: stored) // optimistic concurrency: moved
        }
        let row = materialize(
            table: table, id: id, values: values,
            revision: (stored.revision ?? 0) + 1, previous: stored
        )
        rows[table, default: [:]][id] = row
        return .applied(version: row.version, revision: row.revision)
    }

    // MARK: Store inspection & remote-device simulation

    func storedRow(_ table: CloudTable, id: UUID) -> CloudRow? { rows[table]?[id] }

    func seed(_ row: CloudRow) { rows[row.table, default: [:]][row.id] = row }

    /// Another device soft-deleted the row: tombstone + revision bump.
    func simulateRemoteDelete(
        table: CloudTable, id: UUID, deletedAt: String = "2026-01-05T09:00:00+00:00"
    ) {
        guard let stored = rows[table]?[id] else { return }
        var values = stored.values
        values["deletedAt"] = .string(deletedAt)
        values["updatedAt"] = .string(deletedAt)
        rows[table]?[id] = CloudRow(
            table: table, id: id, version: deletedAt,
            versionDate: SyncTimestamp.date(from: deletedAt),
            revision: (stored.revision ?? 0) + 1, deletedAt: deletedAt, values: values
        )
    }

    /// Another device updated the row: revision bumps, content untouched.
    func simulateRemoteEdit(
        table: CloudTable, id: UUID, updatedAt: String = "2026-01-05T11:00:00+00:00"
    ) {
        guard let stored = rows[table]?[id] else { return }
        var values = stored.values
        values["updatedAt"] = .string(updatedAt)
        rows[table]?[id] = CloudRow(
            table: table, id: id, version: updatedAt,
            versionDate: SyncTimestamp.date(from: updatedAt),
            revision: (stored.revision ?? 0) + 1, deletedAt: stored.deletedAt, values: values
        )
    }

    /// Mirrors PostgREST + trigger semantics: payload columns overwrite,
    /// absent columns keep their stored value, `updated_at`/`revision` are
    /// always server-assigned.
    private func materialize(
        table: CloudTable, id: UUID, values: [String: JSONValue],
        revision: Int, previous: CloudRow?
    ) -> CloudRow {
        var merged = previous?.values ?? [:]
        for (key, value) in values { merged[key] = value }
        let version = nextVersion()
        merged["updatedAt"] = .string(version)
        merged["revision"] = .number(Double(revision))
        var deletedAt: String?
        if case .string(let text)? = merged["deletedAt"] { deletedAt = text }
        return CloudRow(
            table: table, id: id, version: version,
            versionDate: SyncTimestamp.date(from: version),
            revision: revision, deletedAt: deletedAt, values: merged
        )
    }
}

/// Gateway whose fetches block until the test releases them, to prove two
/// requested sync passes never run concurrently.
actor GateGateway: CloudSyncGateway {
    struct GateError: Error {}

    private(set) var fetchStarted = 0
    private var resumed = false

    func waitForResume() async {
        while !resumed { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func resume() { resumed = true }

    func startCount() -> Int { fetchStarted }

    func fetch(table: CloudTable, since cursor: SyncCursor?, limit: Int) async throws -> [CloudRow] {
        fetchStarted += 1
        await waitForResume()
        throw GateError()
    }

    func fetchRow(table: CloudTable, id: UUID) async throws -> CloudRow? { nil }

    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult {
        .applied(version: "ver-gate", revision: 1)
    }

    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseRevision: Int?
    ) async throws -> CloudMutationResult {
        .applied(version: "ver-gate", revision: 1)
    }
}

@MainActor
final class FakeAuth: SyncAuthProviding {
    var isConfigured = true
    var ready = false
    var userID: UUID?

    var syncPhaseReady: Bool { ready }
    var syncUserID: UUID? { ready ? userID : nil }

    @discardableResult
    func prepareSession() async -> Bool { ready }
}

/// Shared mutable clock so backoff windows are deterministic.
final class ClockBox: @unchecked Sendable {
    var date: Date = ClockBox.date("2026-01-05T12:00:00Z") ?? Date()

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

// MARK: - Tests

@MainActor
struct SyncingJournalRepositoryTests {
    private struct Fixture {
        let repo: SyncingJournalRepository
        let local: LocalJournalRepository
        let gateway: FakeGateway
        let auth: FakeAuth
        let container: ModelContainer
        let clock: ClockBox
    }

    /// Long debounce keeps mutation-triggered passes from firing mid-test;
    /// every pass under test is invoked explicitly via `runSyncPass()`.
    private func makeFixture() throws -> Fixture {
        let container = try ModelContainer(
            for: Schema([
                JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
                HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
                SyncCursorRecord.self,
            ]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let local = LocalJournalRepository(container: container)
        let gateway = FakeGateway()
        let auth = FakeAuth()
        let clock = ClockBox()
        let repo = SyncingJournalRepository(
            local: local,
            gateway: gateway,
            auth: auth,
            container: container,
            clock: { clock.date },
            mutationDebounce: .seconds(60)
        )
        return Fixture(repo: repo, local: local, gateway: gateway, auth: auth, container: container, clock: clock)
    }

    private func onlineFixture(userID uid: UUID = UUID()) throws -> Fixture {
        let f = try makeFixture()
        f.auth.ready = true
        f.auth.userID = uid
        return f
    }

    private func makeMatch(fixtureId: Int = 900_001) -> FootballMatch {
        FootballMatch(
            providerFixtureId: fixtureId,
            homeTeam: Team(id: 1, name: "Arsenal", code: "ARS"),
            awayTeam: Team(id: 2, name: "Man City", code: "MCI"),
            competition: MockFootballData.premierLeague,
            kickoffDate: ClockBox.date("2026-01-10T20:00:00Z") ?? Date(),
            status: .scheduled,
            score: nil
        )
    }

    private func journalRecord(_ container: ModelContainer, id: UUID) -> JournalRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<JournalRecord>()))?.first { $0.id == id }
    }

    private func noteRecord(_ container: ModelContainer, id: UUID) -> NoteRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<NoteRecord>()))?.first { $0.id == id }
    }

    private func string(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private static func serverDate(_ text: String) -> Date? {
        SyncTimestamp.date(from: text)
    }

    // MARK: Local-first + durable queue

    @Test("Writes succeed with no session and stay pending; nothing is pushed while auth is unavailable")
    func offlineWritesStayPending() async throws {
        let f = try makeFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        try await f.repo.addNote(
            MatchNote(journalId: journal.id, minute: 12, category: .pressing, content: "High press triggers")
        )

        await f.repo.runSyncPass()

        let calls = await f.gateway.insertCalls
        #expect(calls.isEmpty)
        // Still fully readable locally (local-first).
        #expect(try await f.repo.allEntries().count == 1)
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .pending)
    }

    @Test("Pending mutations survive relaunch (fresh repositories over the same store)")
    func pendingSurvivesRelaunch() async throws {
        let f = try makeFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())

        // "Relaunch": brand-new repositories over the same persistent store.
        let local2 = LocalJournalRepository(container: f.container)
        let repo2 = SyncingJournalRepository(
            local: local2, gateway: f.gateway, auth: f.auth, container: f.container,
            clock: { f.clock.date }, mutationDebounce: .seconds(60)
        )
        f.auth.ready = true
        f.auth.userID = UUID()
        await repo2.runSyncPass()

        let calls = await f.gateway.insertCalls
        #expect(calls.count == 1)
        #expect(calls.first?.table == .journals)
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .synced)
    }

    // MARK: Push ordering & identity

    @Test("Journals push before their children; note insert carries parent and user ids")
    func parentBeforeChild() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)

        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 30, category: .general, content: "Set-piece routine")
        try await f.repo.addNote(note)
        await f.repo.runSyncPass()

        let calls = await f.gateway.insertCalls
        #expect(calls.count == 2)
        #expect(calls[0].table == .journals)
        #expect(calls[1].table == .notes)
        #expect(calls[1].id == note.id)
        #expect(string(calls[1].values["journalId"]) == journal.id.uuidString)
        #expect(string(calls[1].values["userId"]) == uid.uuidString)
        #expect(string(calls[1].values["content"]) == "Set-piece routine")
        // Ordinary inserts state nothing about tombstones except null.
        #expect(calls[1].values["deletedAt"] == nil || calls[1].values["deletedAt"] == .null)
    }

    @Test("Children wait while the parent journal push fails, then flow after it heals")
    func childrenGateOnParent() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 5, category: .general, content: "Wait for me")
        try await f.repo.addNote(note)

        await f.gateway.setInsertError(CloudGatewayError.permanent("rejected"))
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .failed)
        let noteCalls = await f.gateway.insertCalls.filter { $0.table == .notes }
        #expect(noteCalls.isEmpty) // never pushed ahead of its journal

        await f.gateway.setInsertError(nil)
        await f.repo.runSyncPass()
        let afterHeal = await f.gateway.insertCalls.filter { $0.table == .notes }
        #expect(afterHeal.count == 1)
        #expect(record.syncState == .synced)
    }

    @Test("Guest records are claimed by the cloud identity on first sync")
    func guestRecordsAreClaimed() async throws {
        let f = try makeFixture()
        let guest = f.local.localGuestUserId
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        #expect(f.repo.currentUserId == guest)

        let uid = UUID()
        f.auth.ready = true
        f.auth.userID = uid
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.userId == uid)
        #expect(f.repo.currentUserId == uid)
        // Journal list stays visible under the new identity.
        #expect(try await f.repo.allEntries().count == 1)
        let calls = await f.gateway.insertCalls
        #expect(string(calls.first?.values["userId"]) == uid.uuidString)
    }

    // MARK: Backoff and error states

    @Test("Transient push failure schedules exponential backoff; retry lands later")
    func backoffAndRetry() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())

        await f.gateway.setInsertError(CloudGatewayError.transient("offline"))
        await f.repo.runSyncPass()

        var record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .pending)
        #expect(record.syncAttempts == 1)
        #expect(record.nextRetryAt == f.clock.date.addingTimeInterval(2))
        var calls = await f.gateway.insertCalls
        #expect(calls.count == 1)

        // Immediate retry is blocked by the backoff window.
        await f.repo.runSyncPass()
        calls = await f.gateway.insertCalls
        #expect(calls.count == 1)

        // After the window elapses (and the network is back) it succeeds.
        await f.gateway.setInsertError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(3)
        await f.repo.runSyncPass()
        calls = await f.gateway.insertCalls
        #expect(calls.count == 2)
        record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .synced)
        #expect(record.baseVersion == "ver-1")
        #expect(record.baseRevision == 1)
    }

    @Test("Unauthorized keeps rows queued without burning backoff attempts")
    func unauthorizedKeepsQueue() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // journal synced

        try await f.repo.reopen(journalId: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.unauthorized)
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .pending)
        #expect(record.lastSyncError == "unauthorized")
        #expect(record.syncAttempts == 0)
    }

    // MARK: Revision-guarded updates / conflicts

    @Test("Server revision is stored and replayed; a two-device conflict preserves both versions, never unguarded")
    func optimisticConcurrencyRevisionGuard() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass()
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.baseVersion == "ver-1")
        #expect(record.baseRevision == 1) // revision recorded from the insert

        try await f.repo.updatePhase(.firstHalf, for: journal.id)
        // The same journal is edited on a second device: remote revision moves.
        await f.gateway.simulateRemoteEdit(table: .journals, id: journal.id)

        await f.repo.runSyncPass()

        let updates = await f.gateway.updateCalls.filter { $0.table == .journals }
        // The guarded attempt fails against the stale revision; the resolver
        // refetches the remote row and PRESERVES the conflict instead of
        // blindly retrying over the other device's version.
        #expect(updates.map(\.base) == [1])
        #expect(updates.allSatisfy { $0.base != nil }) // never an unguarded update
        #expect(record.syncState == .conflicted)
        #expect(record.lastSyncError == "revision_conflict_preserved")
        #expect(record.currentPhaseRaw == "first_half") // mine: local content kept
        // Theirs: the canonical cloud version mirrored and adopted as base.
        let mirrored = try #require(record.conflictRemoteValues)
        #expect(string(mirrored["currentPhase"]) == "pre_match")
        #expect(record.baseVersion == "2026-01-05T11:00:00+00:00")
        #expect(record.baseRevision == 2)
        // The remote row is untouched: no retry overwrote the newest version.
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(stored.revision == 2)
        #expect(string(stored.values["currentPhase"]) == "pre_match")

        // Conflicted rows wait for explicit resolution — later passes must
        // not push them again.
        await f.repo.runSyncPass()
        let laterUpdates = await f.gateway.updateCalls.filter { $0.table == .journals }
        #expect(laterUpdates.count == updates.count)
        #expect(record.syncState == .conflicted)
    }

    // MARK: Pull

    @Test("Pull applies remote-created journals and notes (other device)")
    func pullCreatesRemoteRows() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        await f.repo.runSyncPass() // nothing queued; cursors start fresh

        let journalId = UUID()
        let noteId = UUID()
        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(id: journalId, userId: uid)])
        await f.gateway.setFetchQueue(.notes, [Self.remoteNotePage(id: noteId, journalId: journalId, userId: uid)])
        await f.repo.runSyncPass()

        let entries = try await f.repo.allEntries()
        #expect(entries.count == 1)
        let notes = try await f.repo.notes(journalId: journalId)
        #expect(notes.count == 1)
        #expect(notes.first?.content == "Away presses in build-up")
        let record = try #require(journalRecord(f.container, id: journalId))
        #expect(record.syncState == .synced)
        #expect(record.baseVersion == "2026-01-04T10:00:00+00:00")
        #expect(record.baseRevision == 3)
    }

    @Test("Pull updates locally synced rows from newer remote versions")
    func pullUpdatesSyncedRows() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1 / revision 1

        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2026-01-06T10:00:00+00:00", revision: 5
        )])
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "half_time_review") // remote applied
        #expect(record.syncState == .synced)
        #expect(record.baseVersion == "2026-01-06T10:00:00+00:00")
        #expect(record.baseRevision == 5)
    }

    @Test("Pull preserves a conflict against unsynced local edits; resolving toward local pushes it")
    func pullPreservesPendingEdits() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1 / revision 1

        // Local edit queued; its push cannot land, so the row is still
        // pending when the pull delivers the other device's version.
        try await f.repo.updatePhase(.secondHalf, for: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        let remoteRow = try #require(Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2026-01-02T00:00:00+00:00", revision: 3
        ).first)
        await f.gateway.seed(remoteRow)
        await f.gateway.setFetchQueue(.journals, [[remoteRow]])
        await f.repo.runSyncPass()

        var record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "second_half") // local edit kept ("mine")
        #expect(record.syncState == .conflicted)
        #expect(record.deletedAt == nil)
        // The remote version is mirrored ("theirs") and adopted as base.
        let mirrored = try #require(record.conflictRemoteValues)
        #expect(string(mirrored["currentPhase"]) == "half_time_review")
        #expect(record.baseVersion == "2026-01-02T00:00:00+00:00")
        #expect(record.baseRevision == 3)
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(stored.revision == 3) // cloud untouched

        // Resolving toward the local copy pushes it, guarded against the
        // remote revision that was adopted at conflict time.
        await f.gateway.setUpdateError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(60) // clear backoff window
        try await f.repo.resolveConflict(id: journal.id, table: .journals, keeping: .local)

        record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "second_half")
        #expect(record.syncState == .synced)
        #expect(record.conflictTheirsJSON == nil)
        #expect(record.conflictDetectedAt == nil)
        let lastUpdate = try #require(await f.gateway.updateCalls.last)
        #expect(lastUpdate.base == 3) // guarded, never blind
        let healed = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(string(healed.values["currentPhase"]) == "second_half")
        #expect(record.baseRevision == healed.revision)
    }

    @Test("A newer remote version over unsynced edits preserves the conflict; resolving toward remote adopts it")
    func pullRemoteNewerPreservesConflict() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1

        try await f.repo.updatePhase(.secondHalf, for: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        // Remote edit timestamped far ahead: previously silent LWW dropped
        // the local edit; now both sides survive until explicit resolution.
        let remoteRow = try #require(Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2036-01-02T00:00:00+00:00", revision: 7
        ).first)
        await f.gateway.seed(remoteRow)
        await f.gateway.setFetchQueue(.journals, [[remoteRow]])
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "second_half") // local content never lost
        #expect(record.syncState == .conflicted)
        #expect(record.conflictDetectedAt != nil)
        let mirrored = try #require(record.conflictRemoteValues)
        #expect(string(mirrored["currentPhase"]) == "half_time_review")
        #expect(record.baseVersion == "2036-01-02T00:00:00+00:00")
        #expect(record.baseRevision == 7)
        // The canonical cloud version stands untouched while conflicted.
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(stored.revision == 7)
        #expect(string(stored.values["currentPhase"]) == "half_time_review")

        // Resolving toward the remote adopts it locally — no cloud write.
        try await f.repo.resolveConflict(id: journal.id, table: .journals, keeping: .remote)
        #expect(record.currentPhaseRaw == "half_time_review")
        #expect(record.syncState == .synced)
        #expect(record.conflictTheirsJSON == nil)
        #expect(record.baseRevision == 7)
        #expect(await f.gateway.updateCalls.filter { $0.table == .journals }.count == 1) // only the failed push
    }

    // MARK: Conflict preservation (two-device regressions)

    @Test("Regression: a stale edit never overwrites the latest remote version; both sides survive until resolution")
    func staleEditNeverOverwritesLatestRemote() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // revision 1 on the remote

        // Device 1 edits while offline from the push perspective.
        try await f.repo.updatePhase(.firstHalf, for: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.repo.runSyncPass() // push fails; the edit stays queued

        // Device 2 lands two newer versions in the meantime.
        await f.gateway.setUpdateError(nil)
        await f.gateway.simulateRemoteEdit(
            table: .journals, id: journal.id, updatedAt: "2026-01-05T12:30:00+00:00"
        )
        await f.gateway.simulateRemoteEdit(
            table: .journals, id: journal.id, updatedAt: "2026-01-05T12:45:00+00:00"
        )

        f.clock.date = f.clock.date.addingTimeInterval(60) // clear backoff window
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        // Every attempt was revision-guarded on this device's stale base
        // (one rejected by the offline error, one by the concurrency
        // guard) — never unguarded, never a blind retry over rev 2 or 3.
        let updates = await f.gateway.updateCalls.filter { $0.table == .journals }
        #expect(updates.allSatisfy { $0.base == 1 })
        #expect(record.syncState == .conflicted)
        #expect(record.currentPhaseRaw == "first_half") // stale edit preserved
        #expect(record.baseRevision == 3) // latest remote adopted as canonical base
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(stored.revision == 3) // latest remote version untouched

        // Explicit resolution toward the local copy lands on top of rev 3.
        try await f.repo.resolveConflict(id: journal.id, table: .journals, keeping: .local)
        #expect(record.syncState == .synced)
        #expect(record.conflictTheirsJSON == nil)
        let healed = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(healed.revision == 4)
        #expect(string(healed.values["currentPhase"]) == "first_half")
    }

    @Test("A newer cloud version observed while conflicted refreshes the mirror without losing the local copy")
    func pullWhileConflictedRefreshesMirror() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass()

        try await f.repo.updatePhase(.secondHalf, for: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.repo.runSyncPass() // edit stays queued

        let first = try #require(Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2036-01-02T00:00:00+00:00", revision: 7
        ).first)
        await f.gateway.setFetchQueue(.journals, [[first]])
        await f.repo.runSyncPass()
        #expect(journalRecord(f.container, id: journal.id)?.syncState == .conflicted)

        // The cloud moves again while the conflict waits.
        let second = try #require(Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "post_match_review",
            version: "2036-02-02T00:00:00+00:00", revision: 9
        ).first)
        await f.gateway.setFetchQueue(.journals, [[second]])
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .conflicted)
        #expect(record.currentPhaseRaw == "second_half") // preserved copy intact
        let mirrored = try #require(record.conflictRemoteValues)
        #expect(string(mirrored["currentPhase"]) == "post_match_review") // refreshed mirror
        #expect(record.baseVersion == "2036-02-02T00:00:00+00:00")
        #expect(record.baseRevision == 9) // newest cloud version is the guard base
    }

    @Test("A fresh local edit on a conflicted row re-queues it; the accepted push ends the conflict")
    func newEditOnConflictedRowHealsOnPush() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass()

        try await f.repo.updatePhase(.firstHalf, for: journal.id)
        await f.gateway.simulateRemoteEdit(table: .journals, id: journal.id)
        await f.repo.runSyncPass()
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.syncState == .conflicted)

        // The user keeps working on this device: the row re-enters the
        // queue; the cloud mirror survives until the push is accepted.
        try await f.repo.updatePhase(.halfTimeReview, for: journal.id)
        #expect(record.syncState == .pending)
        #expect(record.conflictTheirsJSON != nil)

        await f.repo.runSyncPass() // guarded push against the adopted revision
        #expect(record.syncState == .synced)
        #expect(record.currentPhaseRaw == "half_time_review")
        #expect(record.conflictTheirsJSON == nil) // accepted version ends the conflict
        #expect(record.conflictDetectedAt == nil)
        #expect(record.lastSyncError == nil)
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(string(stored.values["currentPhase"]) == "half_time_review")
    }

    // MARK: Tombstones: deletes, resurrection rule, restores

    @Test("Local deletes propagate tombstones; ordinary updates never send deleted_at; journals do not cascade")
    func deleteOperationsPropagateTombstones() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 20, category: .pressing, content: "Trigger")
        try await f.repo.addNote(note)
        await f.repo.runSyncPass() // journal + note synced

        try await f.repo.deleteNote(id: note.id)
        await f.repo.runSyncPass()

        let noteUpdates = await f.gateway.updateCalls.filter { $0.table == .notes }
        #expect(noteUpdates.count == 1)
        let tombstone = try #require(string(noteUpdates[0].values["deletedAt"]))
        #expect(!tombstone.isEmpty) // the actual delete timestamp travels
        let storedNote = try #require(await f.gateway.storedRow(.notes, id: note.id))
        #expect(storedNote.isDeleted)
        let localNote = try #require(noteRecord(f.container, id: note.id))
        #expect(localNote.deletedAt != nil)
        #expect(localNote.syncState == .synced) // tombstone acknowledged
        #expect(try await f.repo.notes(journalId: journal.id).isEmpty)

        try await f.repo.deleteJournal(id: journal.id)
        await f.repo.runSyncPass()
        let journalUpdates = await f.gateway.updateCalls.filter { $0.table == .journals }
        #expect(journalUpdates.last?.values["deletedAt"] != nil)
        let storedJournal = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(storedJournal.isDeleted)
        #expect(try await f.repo.allEntries().isEmpty)
        // Children are NOT cascade-deleted by their parent's tombstone.
        let storedNoteAfter = try #require(await f.gateway.storedRow(.notes, id: note.id))
        #expect(storedNoteAfter.deletedAt == tombstone) // untouched by the journal delete
    }

    @Test("A stale pending update cannot resurrect a remotely deleted note (push race)")
    func stalePendingUpdateCannotResurrectRemoteTombstone() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 33, category: .general, content: "Original")
        try await f.repo.addNote(note)
        await f.repo.runSyncPass() // both synced

        // Device A deletes the note (revision bumps on the server).
        await f.gateway.simulateRemoteDelete(table: .notes, id: note.id)

        // Device B holds a stale unsynced edit of the same note.
        let local = try #require(noteRecord(f.container, id: note.id))
        local.content = "Stale edit made before the delete"
        local.markLocalEdit()
        try f.container.mainContext.save()

        await f.repo.runSyncPass()
        // Push is attempted first, meets the tombstone through the guarded
        // update, and the resolver adopts the delete instead of re-sending.
        let noteUpdates = await f.gateway.updateCalls.filter { $0.table == .notes }
        #expect(noteUpdates.count == 1)
        #expect(noteUpdates[0].values["deletedAt"] == nil) // ordinary update sends no tombstone key
        let record = try #require(noteRecord(f.container, id: note.id))
        #expect(record.deletedAt != nil) // delete wins, locally too
        #expect(record.syncState == .synced)
        #expect(record.lastSyncError == "remote_delete_wins")
        #expect(try await f.repo.notes(journalId: journal.id).isEmpty)

        // Another pass: nothing re-pushes, the note stays deleted everywhere.
        await f.repo.runSyncPass()
        #expect(await f.gateway.updateCalls.filter { $0.table == .notes }.count == 1)
        let stored = try #require(await f.gateway.storedRow(.notes, id: note.id))
        #expect(stored.isDeleted)
    }

    @Test("A remote tombstone observed on pull beats a blocked local edit")
    func remoteTombstoneBeatsPendingEditOnPull() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 10, category: .general, content: "Vulnerable")
        try await f.repo.addNote(note)
        await f.repo.runSyncPass()

        await f.gateway.simulateRemoteDelete(table: .notes, id: note.id)
        let local = try #require(noteRecord(f.container, id: note.id))
        local.content = "Edit that cannot push"
        local.markLocalEdit()
        try f.container.mainContext.save()

        // The push fails (network), so the tombstone is applied by the pull.
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.gateway.setFetchQueue(.notes, [Self.remoteNotePage(
            id: note.id, journalId: journal.id, userId: uid,
            version: "2026-01-05T09:00:00+00:00", revision: 2,
            deletedAt: "2026-01-05T09:00:00+00:00"
        )])
        await f.repo.runSyncPass()

        let record = try #require(noteRecord(f.container, id: note.id))
        #expect(record.deletedAt != nil)
        #expect(record.syncState == .synced)
        #expect(try await f.repo.notes(journalId: journal.id).isEmpty)

        // When connectivity heals the adopted tombstone pushes nothing new.
        await f.gateway.setUpdateError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(10)
        await f.repo.runSyncPass()
        #expect(try await f.repo.notes(journalId: journal.id).isEmpty)
    }

    @Test("Remote deletes beat both synced and stale-edited journals; no resurrection after heal")
    func remoteDeleteWinsOverSyncedAndEditedJournals() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let synced = try await f.repo.startAnalysis(for: makeMatch(fixtureId: 1))
        let edited = try await f.repo.startAnalysis(for: makeMatch(fixtureId: 2))
        await f.repo.runSyncPass() // both synced
        try await f.repo.updatePhase(.firstHalf, for: edited.id) // stale local edit

        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.gateway.setFetchQueue(.journals, [
            Self.remoteJournalPage(id: synced.id, userId: uid, deletedAt: "2026-01-05T09:00:00+00:00")
                + Self.remoteJournalPage(id: edited.id, userId: uid, deletedAt: "2026-01-05T09:00:00+00:00"),
        ])
        await f.repo.runSyncPass()

        #expect(try await f.repo.allEntries().isEmpty)
        // Rows are soft-deleted (kept on disk until the tombstone is settled).
        let syncedRecord = try #require(journalRecord(f.container, id: synced.id))
        #expect(syncedRecord.deletedAt != nil)
        let editedRecord = try #require(journalRecord(f.container, id: edited.id))
        #expect(editedRecord.deletedAt != nil)
        #expect(editedRecord.syncState == .synced) // delete adopted, edit dropped

        // Re-connecting must NOT re-push the stale edit or revive the row.
        await f.gateway.setUpdateError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(10)
        await f.repo.runSyncPass()
        #expect(try await f.repo.allEntries().isEmpty)
        let updates = await f.gateway.updateCalls.filter { $0.table == .journals }
        #expect(updates.filter { $0.id == edited.id }.count <= 1) // only the failed attempt
    }

    @Test("Explicit restore is the only operation allowed to clear a remote tombstone")
    func explicitRestoreClearsRemoteTombstone() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at revision 1

        // Deleted on another device; our pull adopts the tombstone.
        await f.gateway.simulateRemoteDelete(table: .journals, id: journal.id)
        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(
            id: journal.id, userId: uid,
            version: "2026-01-05T09:00:00+00:00", revision: 2,
            deletedAt: "2026-01-05T09:00:00+00:00"
        )])
        await f.repo.runSyncPass()
        #expect(try await f.repo.allEntries().isEmpty)

        // Ordinary edits cannot touch a tombstoned row at all: the row is
        // invisible to write paths, so no update can clear the tombstone.
        await #expect(throws: JournalRepositoryError.journalNotFound(journal.id)) {
            try await f.repo.updatePhase(.firstHalf, for: journal.id)
        }
        #expect(try await f.repo.allEntries().isEmpty)

        // The explicit restore does: deleted_at goes null remotely, row visible.
        try await f.repo.restoreJournal(id: journal.id)
        await f.repo.runSyncPass()
        let restoreCall = try #require(await f.gateway.updateCalls.filter { $0.table == .journals }.last)
        #expect(restoreCall.values["deletedAt"] == .null)
        let stored = try #require(await f.gateway.storedRow(.journals, id: journal.id))
        #expect(!stored.isDeleted)
        let entries = try await f.repo.allEntries()
        #expect(entries.count == 1)
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.deletedAt == nil)
        #expect(record.pendingReactivation == false)
        #expect(record.syncState == .synced)
    }

    @Test("Restoring a note the remote still holds deleted brings it back on both sides")
    func restoreNoteClearsRemoteTombstone() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(journalId: journal.id, minute: 44, category: .general, content: "Corner routine")
        try await f.repo.addNote(note)
        await f.repo.runSyncPass()

        await f.gateway.simulateRemoteDelete(table: .notes, id: note.id)
        await f.gateway.setFetchQueue(.notes, [Self.remoteNotePage(
            id: note.id, journalId: journal.id, userId: uid,
            version: "2026-01-05T09:00:00+00:00", revision: 2,
            deletedAt: "2026-01-05T09:00:00+00:00"
        )])
        await f.repo.runSyncPass()
        #expect(try await f.repo.notes(journalId: journal.id).isEmpty)

        try await f.repo.restoreNote(id: note.id)
        await f.repo.runSyncPass()

        let stored = try #require(await f.gateway.storedRow(.notes, id: note.id))
        #expect(!stored.isDeleted)
        let notes = try await f.repo.notes(journalId: journal.id)
        #expect(notes.count == 1)
        #expect(notes.first?.content == "Corner routine")
    }

    // MARK: Field serialization (added_time / formation)

    @Test("added_time and the formation column survive the full push round trip")
    func addedTimeAndFormationPushSerialization() async throws {
        let f = try onlineFixture()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        // 45+3 note, 90+5 snapshot with a 4-3-3 label, plain snapshot without.
        let note = MatchNote(
            journalId: journal.id, minute: 45, addedTime: 3, category: .pressing, content: "Stoppage press"
        )
        try await f.repo.addNote(note)
        let board = SnapshotPayload(
            formationLabel: "4-3-3", players: [], annotations: []
        )
        let snapshot = TacticalSnapshot(
            journalId: journal.id, teamSide: .home, minute: 90, addedTime: 5,
            phase: .inPossession, payload: board, note: "Build-up shape"
        )
        try await f.repo.addSnapshot(snapshot)
        let plain = TacticalSnapshot(
            journalId: journal.id, teamSide: .away, minute: nil, phase: .outOfPossession,
            payload: SnapshotPayload(formationLabel: nil, players: [], annotations: [])
        )
        try await f.repo.addSnapshot(plain)
        await f.repo.runSyncPass()

        let noteInsert = try #require(await f.gateway.insertCalls.first { $0.table == .notes })
        #expect(noteInsert.values["minute"] == .number(45))
        #expect(noteInsert.values["addedTime"] == .number(3))

        let snapshotInserts = await f.gateway.insertCalls.filter { $0.table == .snapshots }
        let withFormation = try #require(snapshotInserts.first { $0.id == snapshot.id })
        #expect(withFormation.values["addedTime"] == .number(5))
        #expect(withFormation.values["formation"] == .string("4-3-3")) // column mirrors payload label
        let withoutFormation = try #require(snapshotInserts.first { $0.id == plain.id })
        #expect(withoutFormation.values["formation"] == .null)
        #expect(withoutFormation.values["addedTime"] == .null) // minute is nil too

        // And the stored remote rows carry the same values.
        let storedNote = try #require(await f.gateway.storedRow(.notes, id: note.id))
        #expect(storedNote.values["addedTime"] == .number(3))
        let storedSnapshot = try #require(await f.gateway.storedRow(.snapshots, id: snapshot.id))
        #expect(storedSnapshot.values["formation"] == .string("4-3-3"))
    }

    @Test("Pulled added_time and formation land in local records; minute labels read 45+3 / 90+5")
    func addedTimeAndFormationPullSerialization() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)
        let journalId = UUID()
        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(id: journalId, userId: uid)])
        await f.gateway.setFetchQueue(.notes, [Self.remoteNotePage(
            id: UUID(), journalId: journalId, userId: uid, minute: 45, addedTime: 3
        )])
        await f.gateway.setFetchQueue(.snapshots, [Self.remoteSnapshotPage(
            id: UUID(), journalId: journalId, userId: uid, minute: 90, addedTime: 5, formation: "3-5-2"
        )])
        await f.repo.runSyncPass()

        let notes = try await f.repo.notes(journalId: journalId)
        let pulledNote = try #require(notes.first)
        #expect(pulledNote.minute == 45)
        #expect(pulledNote.addedTime == 3)
        #expect(pulledNote.timeLabel == "45+3")

        let snapshots = try await f.repo.snapshots(journalId: journalId)
        let pulledSnapshot = try #require(snapshots.first)
        #expect(pulledSnapshot.addedTime == 5)
        #expect(pulledSnapshot.timeLabel == "90+5")
        #expect(pulledSnapshot.payload.formationLabel == "3-5-2")
    }

    @Test("Match clock labels stoppage minutes as football does")
    func matchClockLabels() {
        #expect(MatchClock.label(minute: 67, addedTime: nil) == "67")
        #expect(MatchClock.label(minute: 45, addedTime: 3) == "45+3")
        #expect(MatchClock.label(minute: 90, addedTime: 5) == "90+5")
        #expect(MatchClock.label(minute: 30, addedTime: 0) == "30")
        #expect(MatchClock.label(minute: nil, addedTime: 3) == nil)
    }

    // MARK: Sync lifecycle through the composition root

    @Test("AppEnvironment starts the sync loop for a configured engine and stays inert without one")
    @MainActor func syncLoopStartsThroughAppEnvironment() async throws {
        let f = try makeFixture()

        // Configured engine: the lifecycle is exposed and startSyncLoop runs it.
        let environment = AppEnvironment(
            modelContainer: f.container,
            journalRepository: f.repo,
            sessionStore: SessionStore(config: nil)
        )
        let lifecycle = try #require(environment.syncLifecycle)
        #expect(lifecycle.isSyncLoopStarted == false)
        environment.startSyncLoop()
        #expect(lifecycle.isSyncLoopStarted == true)
        #expect(f.repo.isSyncLoopStarted == true)

        // Local-only build: no engine, nothing silently pretends to sync.
        let localOnly = AppEnvironment(
            modelContainer: f.container,
            journalRepository: LocalJournalRepository(container: f.container),
            sessionStore: SessionStore(config: nil)
        )
        #expect(localOnly.syncLifecycle == nil)
        localOnly.startSyncLoop() // must not crash, must be a visible no-op
        await localOnly.refreshFromCloud()
    }

    // MARK: Per-table compound cursors

    @Test("Per-table compound cursors page through results and persist between passes")
    func compoundCursors() async throws {
        let f = try onlineFixture()
        let uid = try #require(f.auth.userID)

        var page1: [CloudRow] = []
        for index in 0..<200 {
            page1.append(contentsOf: Self.remoteJournalPage(
                id: UUID(),
                userId: uid,
                fixtureId: 10_000 + index,
                version: String(format: "2026-01-04T10:%02d:%02d+00:00", index / 60, index % 60)
            ))
        }
        let lastOfPage1 = try #require(page1.last)
        let page2 = Self.remoteJournalPage(id: UUID(), userId: uid, fixtureId: 99_999, version: "2026-01-04T11:00:00+00:00")
        await f.gateway.setFetchQueue(.journals, [page1, page2])

        await f.repo.runSyncPass()

        let journalFetches = await f.gateway.fetchCalls.filter { $0.table == .journals }
        #expect(journalFetches.count == 2)
        #expect(journalFetches[0].since == nil)
        #expect(journalFetches[1].since == SyncCursor(version: lastOfPage1.version, rowId: lastOfPage1.id))
        #expect(try await f.repo.allEntries().count == 201)

        // The stopped-after page-2 position is persisted for the next pass.
        let cursorRecord = (try? f.container.mainContext.fetch(FetchDescriptor<SyncCursorRecord>()))?
            .first { $0.tableName == "match_journals" }
        #expect(cursorRecord?.cursor == SyncCursor(
            version: "2026-01-04T11:00:00+00:00",
            rowId: try #require(page2.first?.id)
        ))
    }

    // MARK: Concurrency

    @Test("Requested passes never overlap; a second request reruns after the first finishes")
    func noConcurrentSyncPasses() async throws {
        let container = try ModelContainer(
            for: Schema([
                JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
                HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
                SyncCursorRecord.self,
            ]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let gateway = GateGateway()
        let auth = FakeAuth()
        auth.ready = true
        auth.userID = UUID()
        let repo = SyncingJournalRepository(
            local: LocalJournalRepository(container: container),
            gateway: gateway,
            auth: auth,
            container: container,
            mutationDebounce: .seconds(60)
        )

        let firstPass = Task { @MainActor in await repo.runSyncPass() }
        try? await Task.sleep(for: .milliseconds(50))
        // Second request while the first is blocked: only queues a rerun.
        await repo.runSyncPass()
        #expect(await gateway.startCount() == 1)
        // Release the blocked fetch; the first pass finishes and the
        // queued rerun then executes.
        await gateway.resume()
        await firstPass.value

        // The rerun pass now reaches the gateway.
        for _ in 0..<200 {
            if await gateway.startCount() >= 2 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.startCount() >= 2)
    }

    // MARK: Row builders

    private static func remoteJournalPage(
        id: UUID,
        userId: UUID,
        fixtureId: Int = 555,
        phase: String = "pre_match",
        version: String = "2026-01-04T10:00:00+00:00",
        revision: Int = 3,
        deletedAt: String? = nil
    ) -> [CloudRow] {
        [CloudRow(
            table: .journals,
            id: id,
            version: version,
            versionDate: serverDate(version),
            revision: revision,
            deletedAt: deletedAt,
            values: [
                "id": .string(id.uuidString),
                "userId": .string(userId.uuidString),
                "fixtureId": .number(Double(fixtureId)),
                "analysisStatus": .string("in_progress"),
                "currentPhase": .string(phase),
                "matchSnapshot": .object([
                    "fixtureId": .number(Double(fixtureId)),
                    "homeTeamName": .string("Arsenal"),
                    "homeTeamCode": .string("ARS"),
                    "awayTeamName": .string("Chelsea"),
                    "awayTeamCode": .string("CHE"),
                    "competitionName": .string("Premier League"),
                    "kickoffDate": .string("2026-01-10T20:00:00Z"),
                ]),
                "createdAt": .string("2026-01-03T09:00:00+00:00"),
                "updatedAt": .string(version),
                "revision": .number(Double(revision)),
                "deletedAt": deletedAt.map { .string($0) } ?? .null,
            ]
        )]
    }

    private static func remoteNotePage(
        id: UUID,
        journalId: UUID,
        userId: UUID,
        minute: Int = 67,
        addedTime: Int? = nil,
        content: String = "Away presses in build-up",
        version: String = "2026-01-04T10:30:00+00:00",
        revision: Int = 2,
        deletedAt: String? = nil
    ) -> [CloudRow] {
        [CloudRow(
            table: .notes,
            id: id,
            version: version,
            versionDate: serverDate(version),
            revision: revision,
            deletedAt: deletedAt,
            values: [
                "id": .string(id.uuidString),
                "journalId": .string(journalId.uuidString),
                "userId": .string(userId.uuidString),
                "minute": .number(Double(minute)),
                "addedTime": addedTime.map { .number(Double($0)) } ?? .null,
                "category": .string("pressing"),
                "tags": .array([.string("high_press")]),
                "teamSide": .string("away"),
                "playerRef": .null,
                "content": .string(content),
                "createdAt": .string("2026-01-04T10:30:00+00:00"),
                "updatedAt": .string(version),
                "revision": .number(Double(revision)),
                "deletedAt": deletedAt.map { .string($0) } ?? .null,
            ]
        )]
    }

    private static func remoteSnapshotPage(
        id: UUID,
        journalId: UUID,
        userId: UUID,
        minute: Int = 90,
        addedTime: Int? = nil,
        formation: String? = "4-3-3",
        version: String = "2026-01-04T11:00:00+00:00",
        revision: Int = 4,
        deletedAt: String? = nil
    ) -> [CloudRow] {
        var payload: [String: JSONValue] = [
            "schemaVersion": .number(1),
            "players": .array([]),
            "annotations": .array([]),
        ]
        payload["formationLabel"] = formation.map { .string($0) } ?? .null
        return [CloudRow(
            table: .snapshots,
            id: id,
            version: version,
            versionDate: serverDate(version),
            revision: revision,
            deletedAt: deletedAt,
            values: [
                "id": .string(id.uuidString),
                "journalId": .string(journalId.uuidString),
                "userId": .string(userId.uuidString),
                "teamSide": .string("home"),
                "minute": .number(Double(minute)),
                "addedTime": addedTime.map { .number(Double($0)) } ?? .null,
                "gamePhase": .string("in_possession"),
                "formation": formation.map { .string($0) } ?? .null,
                "payload": .object(payload),
                "description": .string("Pulled shape"),
                "createdAt": .string("2026-01-04T11:00:00+00:00"),
                "updatedAt": .string(version),
                "revision": .number(Double(revision)),
                "deletedAt": deletedAt.map { .string($0) } ?? .null,
            ]
        )]
    }
}

// MARK: - FakeGateway scripted setters

extension FakeGateway {
    func setInsertError(_ error: (any Error)?) { insertError = error }
    func setUpdateError(_ error: (any Error)?) { updateError = error }
    func setFetchQueue(_ table: CloudTable, _ pages: [[CloudRow]]) { fetchQueues[table] = pages }
}
