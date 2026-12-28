import Testing
import Foundation
import SwiftData
@testable import TacticLog

// MARK: - Test doubles

/// Scripted cloud stand-in: serves queued fetch pages, records every
/// mutation, and can fail inserts/updates on demand.
actor FakeGateway: CloudSyncGateway {
    private(set) var insertCalls: [(table: CloudTable, id: UUID, values: [String: JSONValue])] = []
    private(set) var updateCalls: [(table: CloudTable, id: UUID, base: String?)] = []
    private(set) var fetchCalls: [(table: CloudTable, since: SyncCursor?)] = []

    var insertError: (any Error)?
    var updateError: (any Error)?
    /// One-shot replacement for the next update result (conflict scripts).
    var nextUpdateResult: CloudMutationResult?
    var fetchQueues: [CloudTable: [[CloudRow]]] = [:]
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

    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult {
        insertCalls.append((table, id, values))
        if let insertError { throw insertError }
        return .init(outcome: .applied, version: nextVersion())
    }

    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseVersion: String?
    ) async throws -> CloudMutationResult {
        updateCalls.append((table, id, baseVersion))
        if let override = nextUpdateResult {
            nextUpdateResult = nil
            return override
        }
        if let updateError { throw updateError }
        return .init(outcome: .applied, version: nextVersion())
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

    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult {
        .init(outcome: .applied, version: "ver-gate")
    }

    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseVersion: String?
    ) async throws -> CloudMutationResult {
        .init(outcome: .applied, version: "ver-gate")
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
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid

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
    }

    @Test("Children wait while the parent journal push fails, then flow after it heals")
    func childrenGateOnParent() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        f.auth.userID = UUID()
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
        let f = try makeFixture()
        f.auth.ready = true
        f.auth.userID = UUID()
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
    }

    @Test("Unauthorized keeps rows queued without burning backoff attempts")
    func unauthorizedKeepsQueue() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        f.auth.userID = UUID()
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

    // MARK: Version tokens / conflicts

    @Test("Updates carry the server version token; a detected conflict re-pushes unguarded (last-write-wins)")
    func optimisticConcurrencyToken() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        f.auth.userID = UUID()
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass()
        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.baseVersion == "ver-1")

        try await f.repo.updatePhase(.firstHalf, for: journal.id)
        // Remote copy moved underneath us on another device.
        await f.gateway.setNextUpdateResult(.init(outcome: .versionConflict, version: nil))
        await f.repo.runSyncPass()

        // Guarded attempt failed with a conflict; the pass' second push
        // re-sends without the stale token instead of silently overwriting.
        let updates = await f.gateway.updateCalls
        #expect(updates.count == 1)
        #expect(updates[0].base == "ver-1")
        let inserts = await f.gateway.insertCalls
        #expect(inserts.count == 2) // original + unguarded conflict re-push
        #expect(record.syncState == .synced)
        #expect(record.baseVersion == "ver-2")
        #expect(record.currentPhaseRaw == "first_half")
    }

    // MARK: Pull

    @Test("Pull applies remote-created journals and notes (other device)")
    func pullCreatesRemoteRows() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid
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
    }

    @Test("Pull updates locally synced rows from newer remote versions")
    func pullUpdatesSyncedRows() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1

        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review", version: "2026-01-06T10:00:00+00:00"
        )])
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "half_time_review") // remote applied
        #expect(record.syncState == .synced)
        #expect(record.baseVersion == "2026-01-06T10:00:00+00:00")
    }

    @Test("Pull never overwrites unsynced local edits; newer local content wins")
    func pullPreservesPendingEdits() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1

        // Local edit (updatedAt is "now", newer than the remote version).
        try await f.repo.updatePhase(.secondHalf, for: journal.id)
        // Its push cannot land, so the row is still pending when the pull
        // delivers the other device's older edit.
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2026-01-02T00:00:00+00:00"
        )])
        await f.repo.runSyncPass()

        var record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "second_half") // local edit kept
        #expect(record.syncState == .pending)

        // Once connectivity returns, the local version lands last-write-wins.
        await f.gateway.setUpdateError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(5)
        await f.repo.runSyncPass()
        record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "second_half")
        #expect(record.syncState == .synced)
    }

    @Test("A newer remote edit wins over an older unsynced local edit (documented LWW)")
    func pullRemoteNewerWins() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid
        let journal = try await f.repo.startAnalysis(for: makeMatch())
        await f.repo.runSyncPass() // synced at ver-1

        try await f.repo.updatePhase(.secondHalf, for: journal.id)
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        // Remote edit timestamped in the future: newer than the local one.
        await f.gateway.setFetchQueue(.journals, [Self.remoteJournalPage(
            id: journal.id, userId: uid, phase: "half_time_review",
            version: "2036-01-02T00:00:00+00:00"
        )])
        await f.repo.runSyncPass()

        let record = try #require(journalRecord(f.container, id: journal.id))
        #expect(record.currentPhaseRaw == "half_time_review") // remote wins
        #expect(record.baseVersion == "2036-01-02T00:00:00+00:00")
    }

    @Test("Tombstones delete synced rows; locally edited rows survive until re-pushed")
    func tombstonePolicy() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid
        let synced = try await f.repo.startAnalysis(for: makeMatch(fixtureId: 1))
        let edited = try await f.repo.startAnalysis(for: makeMatch(fixtureId: 2))
        await f.repo.runSyncPass() // both synced
        try await f.repo.updatePhase(.firstHalf, for: edited.id) // local edit again

        // The edited row cannot push, so its remote tombstone is observed
        // while the local edit is still unsynced.
        await f.gateway.setUpdateError(CloudGatewayError.transient("offline"))
        await f.gateway.setFetchQueue(.journals, [
            Self.remoteJournalPage(id: synced.id, userId: uid, deletedAt: "2026-01-05T00:00:00+00:00")
                + Self.remoteJournalPage(id: edited.id, userId: uid, deletedAt: "2026-01-05T00:00:00+00:00"),
        ])
        await f.repo.runSyncPass()

        var entries = try await f.repo.allEntries()
        #expect(entries.count == 1)
        #expect(entries.first?.journal.id == edited.id)
        #expect(journalRecord(f.container, id: synced.id) == nil)

        // Re-connecting re-pushes the edit and re-activates the remote row.
        await f.gateway.setUpdateError(nil)
        f.clock.date = f.clock.date.addingTimeInterval(5)
        await f.repo.runSyncPass()
        entries = try await f.repo.allEntries()
        #expect(entries.count == 1)
        let record = try #require(journalRecord(f.container, id: edited.id))
        #expect(record.syncState == .synced)
    }

    @Test("Per-table compound cursors page through results and persist between passes")
    func compoundCursors() async throws {
        let f = try makeFixture()
        f.auth.ready = true
        let uid = UUID()
        f.auth.userID = uid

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
        deletedAt: String? = nil
    ) -> [CloudRow] {
        [CloudRow(
                table: .journals,
            id: id,
            version: version,
            versionDate: serverDate(version),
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
                "deletedAt": deletedAt.map { .string($0) } ?? .null,
            ]
        )]
    }

    private static func remoteNotePage(id: UUID, journalId: UUID, userId: UUID) -> [CloudRow] {
        [CloudRow(
            table: .notes,
            id: id,
            version: "2026-01-04T10:30:00+00:00",
            versionDate: serverDate("2026-01-04T10:30:00+00:00"),
            deletedAt: nil,
            values: [
                "id": .string(id.uuidString),
                "journalId": .string(journalId.uuidString),
                "userId": .string(userId.uuidString),
                "minute": .number(67),
                "category": .string("pressing"),
                "tags": .array([.string("high_press")]),
                "teamSide": .string("away"),
                "playerRef": .null,
                "content": .string("Away presses in build-up"),
                "createdAt": .string("2026-01-04T10:30:00+00:00"),
                "updatedAt": .string("2026-01-04T10:30:00+00:00"),
                "deletedAt": .null,
            ]
        )]
    }
}

// MARK: - FakeGateway scripted setters

extension FakeGateway {
    func setInsertError(_ error: (any Error)?) { insertError = error }
    func setUpdateError(_ error: (any Error)?) { updateError = error }
    func setNextUpdateResult(_ result: CloudMutationResult?) { nextUpdateResult = result }
    func setFetchQueue(_ table: CloudTable, _ pages: [[CloudRow]]) { fetchQueues[table] = pages }
}
