import Foundation
import SwiftData
import Network
import UIKit

/// Auth surface the sync coordinator needs, kept as a protocol so tests can
/// drive authentication transitions without a live Supabase server.
@MainActor
protocol SyncAuthProviding: AnyObject {
    var isConfigured: Bool { get }
    /// `true` once an anonymous or email session is active.
    var syncPhaseReady: Bool { get }
    var syncUserID: UUID? { get }
    /// Restores/creates the anonymous session; returns whether sync may run.
    @discardableResult func prepareSession() async -> Bool
}

extension SessionStore: SyncAuthProviding {
    var isConfigured: Bool { hasCloudAccess }
    var syncPhaseReady: Bool { phase == .anonymous || phase == .email }
    var syncUserID: UUID? { syncPhaseReady ? userID : nil }
    @discardableResult
    func prepareSession() async -> Bool {
        await ensureAnonymousSession()
        return syncPhaseReady
    }
}

/// Journal repository wrapper adding cloud synchronization (M2) behind the
/// unchanged `JournalRepository` interface:
///
/// * **Local-first**: every call goes to `LocalJournalRepository` first and
///   completes without the network; the cloud catch-up runs afterwards.
/// * **Durable queue**: pending mutations live in the SwiftData records
///   themselves (`SyncStatusStorable`), surviving termination and relaunch.
/// * **Push**: journals before their children (composite FK ordering),
///   idempotent client-UUID inserts, exponential backoff, optimistic
///   concurrency via the server `revision` token; rejections resolve
///   against the freshly fetched remote row, never blind re-sends.
/// * **Tombstones**: deletes are soft deletes whose tombstones propagate;
///   only an explicit restore may clear a tombstone — stale edits can
///   never resurrect deleted rows.
/// * **Pull**: per-table compound `(updated_at, id)` cursors, includes
///   tombstones, and never overwrites rows with unsynced local edits.
/// * **Identity**: pre-session (guest-UUID) records are claimed once by the
///   Supabase user id — never records belonging to another account.
@MainActor
final class SyncingJournalRepository: JournalRepository {
    private let local: LocalJournalRepository
    private let gateway: any CloudSyncGateway
    private let auth: (any SyncAuthProviding)?
    private let container: ModelContainer
    private let clock: @MainActor () -> Date
    private let mutationDebounce: Duration

    private var syncLoopStarted = false
    private var syncing = false
    private var rerunRequested = false
    private var scheduleWorkItem: Task<Void, Never>?
    private var claimDoneFor: UUID?
    private let connectivity = ConnectivityWatcher()
    private var observers: [NSObjectProtocol] = []

    init(
        local: LocalJournalRepository,
        gateway: any CloudSyncGateway,
        auth: (any SyncAuthProviding)?,
        container: ModelContainer,
        clock: @escaping @MainActor () -> Date = { .now },
        mutationDebounce: Duration = .milliseconds(400)
    ) {
        self.local = local
        self.gateway = gateway
        self.auth = auth
        self.container = container
        self.clock = clock
        self.mutationDebounce = mutationDebounce
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    var currentUserId: UUID { local.currentUserId }

    // MARK: - JournalRepository passthrough (local-first + mutation trigger)

    func journal(forFixtureId fixtureId: Int) async throws -> MatchJournal? {
        adoptActiveIdentity()
        return try await local.journal(forFixtureId: fixtureId)
    }

    func journal(forFixtureId fixtureId: Int, provider: MatchDataProviderID) async throws -> MatchJournal? {
        adoptActiveIdentity()
        return try await local.journal(forFixtureId: fixtureId, provider: provider)
    }

    func journal(matching match: FootballMatch) async throws -> MatchJournal? {
        adoptActiveIdentity()
        // Linking inside the local store marks the journal dirty; the same
        // sync schedule other mutations use picks the new reference up.
        let journal = try await local.journal(matching: match)
        if journal?.linkedRefs.isEmpty == false {
            scheduleSync()
        }
        return journal
    }

    @discardableResult
    func startAnalysis(for match: FootballMatch) async throws -> MatchJournal {
        adoptActiveIdentity()
        let journal = try await local.startAnalysis(for: match)
        scheduleSync()
        return journal
    }

    func addNote(_ note: MatchNote) async throws {
        adoptActiveIdentity()
        try await local.addNote(note)
        scheduleSync()
    }

    func addSnapshot(_ snapshot: TacticalSnapshot) async throws {
        adoptActiveIdentity()
        try await local.addSnapshot(snapshot)
        scheduleSync()
    }

    func updatePhase(_ phase: AnalysisPhase, for journalId: UUID) async throws {
        adoptActiveIdentity()
        try await local.updatePhase(phase, for: journalId)
        scheduleSync()
    }

    @discardableResult
    func refreshSnapshot(for match: FootballMatch) async throws -> MatchJournal {
        adoptActiveIdentity()
        let journal = try await local.refreshSnapshot(for: match)
        scheduleSync()
        return journal
    }

    func markCompleted(journalId: UUID) async throws {
        adoptActiveIdentity()
        try await local.markCompleted(journalId: journalId)
        scheduleSync()
    }

    func reopen(journalId: UUID) async throws {
        adoptActiveIdentity()
        try await local.reopen(journalId: journalId)
        scheduleSync()
    }

    func deleteJournal(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.deleteJournal(id: id)
        scheduleSync()
    }

    func deleteNote(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.deleteNote(id: id)
        scheduleSync()
    }

    func deleteSnapshot(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.deleteSnapshot(id: id)
        scheduleSync()
    }

    func restoreJournal(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.restoreJournal(id: id)
        scheduleSync()
    }

    func restoreNote(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.restoreNote(id: id)
        scheduleSync()
    }

    func restoreSnapshot(id: UUID) async throws {
        adoptActiveIdentity()
        try await local.restoreSnapshot(id: id)
        scheduleSync()
    }

    func allEntries() async throws -> [JournalEntry] {
        adoptActiveIdentity()
        return try await local.allEntries()
    }

    func notes(journalId: UUID) async throws -> [MatchNote] {
        adoptActiveIdentity()
        return try await local.notes(journalId: journalId)
    }

    func snapshots(journalId: UUID) async throws -> [TacticalSnapshot] {
        adoptActiveIdentity()
        return try await local.snapshots(journalId: journalId)
    }

    func snapshot(id: UUID) async throws -> TacticalSnapshot? {
        adoptActiveIdentity()
        return try await local.snapshot(id: id)
    }

    // MARK: - Triggers

    /// Subscribes launch/foreground/auth-recovery/connectivity triggers and
    /// runs the first pass. Called once from the app scene.
    func startSyncLoop() {
        guard !syncLoopStarted else { return }
        syncLoopStarted = true

        observers.append(NotificationCenter.default.addObserver(
            forName: SessionStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleSync() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleSync() }
        })
        connectivity.onRestored = { [weak self] in self?.scheduleSync() }
        connectivity.start()
        scheduleSync()
    }

    /// Explicit pull+push request (pull-to-refresh, debug actions).
    func refreshFromCloud() async {
        await runSyncPass()
    }

    // MARK: - Conflict resolution

    /// Which side of a preserved sync conflict to keep.
    enum ConflictSide: Sendable {
        /// Keep this device's version; it re-enters the push queue under
        /// the revision guard (a still-newer cloud version re-preserves
        /// the conflict instead of being overwritten).
        case local
        /// Accept the canonical cloud version and discard the preserved
        /// local edit from the row's columns.
        case remote
    }

    /// Explicitly resolves a preserved whole-row conflict. Rows parked in
    /// `.conflicted` never change on their own — no automatic push, no
    /// silent overwrite — until this is called (a future resolution UI
    /// presents the record's content against `conflictRemoteValues`).
    func resolveConflict(id: UUID, table: CloudTable, keeping side: ConflictSide) async throws {
        guard let record = syncableRecord(id: id, table: table),
              record.syncState == .conflicted
        else { return }
        switch side {
        case .remote:
            adoptMirroredRemote(record, table: table)
            record.clearConflict()
            record.syncState = .synced
            record.syncAttempts = 0
            record.nextRetryAt = nil
            record.lastSyncError = nil
            try container.mainContext.save()
        case .local:
            record.clearConflict()
            record.markLocalEdit(at: clock())
            try container.mainContext.save()
            // Push now under the adopted remote revision as guard; if the
            // cloud moved on again the guarded update fails and the
            // conflict is re-preserved — the remote is never overwritten
            // blindly.
            await pushAllPending()
            try container.mainContext.save()
        }
    }

    private func syncableRecord(id: UUID, table: CloudTable) -> (any SyncStatusStorable)? {
        switch table {
        case .journals: journalRecord(id: id)
        case .notes: noteRecord(id: id)
        case .snapshots: snapshotRecord(id: id)
        case .halfTimeReviews: halfTimeReviewRecord(id: id)
        case .postMatchReviews: postMatchReviewRecord(id: id)
        }
    }

    /// Writes the mirrored remote content back into the record's columns
    /// for a `.remote` resolution (same column mapping the pull uses).
    private func adoptMirroredRemote<R: SyncStatusStorable>(_ record: R, table: CloudTable) {
        guard let values = record.conflictRemoteValues else { return }
        let version = record.baseVersion ?? ""
        let row = CloudRow(
            table: table,
            id: record.id,
            version: version,
            versionDate: SyncTimestamp.date(from: version),
            revision: record.baseRevision,
            deletedAt: nil,
            values: values
        )
        switch record {
        case let r as JournalRecord:
            _ = Self.applyJournalColumns(from: row, to: r)
        case let r as NoteRecord:
            if let journal = r.journal {
                _ = Self.applyNoteColumns(from: row, to: r, journal: journal)
            }
        case let r as SnapshotRecord:
            if let journal = r.journal {
                _ = Self.applySnapshotColumns(from: row, to: r, journal: journal)
            }
        case let r as HalfTimeReviewRecord:
            if let journal = r.journal {
                _ = Self.applyHalfTimeReviewColumns(from: row, to: r, journal: journal)
            }
        case let r as PostMatchReviewRecord:
            if let journal = r.journal {
                _ = Self.applyPostMatchReviewColumns(from: row, to: r, journal: journal)
            }
        default:
            break
        }
    }

    /// Coalescing scheduler: bursts of mutations collapse into one pass,
    /// and passes never overlap (no concurrent duplicate sync jobs).
    private func scheduleSync() {
        guard auth?.isConfigured ?? false else { return }
        scheduleWorkItem?.cancel()
        scheduleWorkItem = Task { [weak self] in
            try? await Task.sleep(for: self?.mutationDebounce ?? .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            await self.runSyncPass()
        }
    }

    // MARK: - Sync pass

    /// One full push→pull cycle. Re-entrant calls request a follow-up
    /// instead of running concurrently.
    func runSyncPass() async {
        guard auth?.isConfigured ?? false else { return }
        guard !syncing else {
            rerunRequested = true
            return
        }
        syncing = true
        defer {
            syncing = false
            if rerunRequested {
                rerunRequested = false
                Task { [weak self] in await self?.runSyncPass() }
            }
        }

        guard await auth?.prepareSession() == true, let uid = auth?.syncUserID else {
            return // auth unavailable; pending rows simply stay pending
        }
        local.setActiveUserId(uid)
        claimLocalRecordsIfNeeded(as: uid)
        resetStaleSyncingStates()

        await pushAllPending()
        await pullAll()
        // Children that waited on a parent journal pushed during the pull,
        // or journals freed by tombstone handling, get their turn now.
        await pushAllPending()
    }

    /// Makes pre-session guest records visible under the cloud identity and
    /// repoints them (once per session). Only never-pushed local records can
    /// carry the guest id, so another account's data is never reassigned.
    private func claimLocalRecordsIfNeeded(as uid: UUID) {
        let guest = local.localGuestUserId
        guard uid != guest, claimDoneFor != uid else { return }
        claimDoneFor = uid
        var changed = false
        for record in journalRecords where record.userId == guest {
            record.userId = uid
            changed = true
        }
        if changed { try? container.mainContext.save() }
    }

    /// A crash mid-push leaves rows in `.syncing`; requeue them.
    private func resetStaleSyncingStates() {
        var changed = false
        for record in allSyncableRecords() where record.syncState == .syncing {
            record.syncState = .pending
            changed = true
        }
        if changed { try? container.mainContext.save() }
    }

    // MARK: - Push

    private func pushAllPending() async {
        // Parent-before-child: journals carry the (id, user_id) target of
        // every composite FK, so children only push once the journal is
        // confirmed `.synced` (exists remotely for this user).
        for record in pendingJournals() {
            await push(record, table: .journals) { journal, uid in
                Self.journalValues(journal, userId: uid)
            }
        }
        for record in pendingNotes() {
            await pushChild(record, table: .notes, payload: Self.noteValues)
        }
        for record in pendingSnapshots() {
            await pushChild(record, table: .snapshots, payload: Self.snapshotValues)
        }
        for record in pendingHalfTimeReviews() {
            await pushChild(record, table: .halfTimeReviews, payload: Self.halfTimeReviewValues)
        }
        for record in pendingPostMatchReviews() {
            await pushChild(record, table: .postMatchReviews, payload: Self.postMatchReviewValues)
        }
    }

    /// Pushes one journal record. Returns after its terminal state is saved.
    private func push<R: SyncStatusStorable>(
        _ record: R,
        table: CloudTable,
        values: @MainActor (R, UUID) -> [String: JSONValue]?
    ) async {
        guard record.needsPush, !record.pushBlocked(until: clock()) else { return }
        guard let uid = auth?.syncUserID else { return }
        guard let payload = values(record, uid) else {
            record.syncState = .failed
            record.lastSyncError = "local record unreadable"
            try? container.mainContext.save()
            return
        }

        record.syncState = .syncing
        try? container.mainContext.save()

        do {
            let result: CloudMutationResult
            if record.baseRevision == nil {
                result = try await gateway.insert(table: table, id: record.id, values: payload)
            } else {
                result = try await gateway.update(
                    table: table, id: record.id, values: payload, baseRevision: record.baseRevision
                )
            }
            await applyPushResult(result, to: record, table: table, payload: payload)
        } catch CloudGatewayError.unauthorized {
            // Keep the row queued without burning backoff attempts; the
            // auth-recovery trigger re-runs the pass after re-login.
            record.syncState = .pending
            record.lastSyncError = "unauthorized"
        } catch let error as CloudGatewayError {
            switch error {
            case .permanent(let message):
                record.syncState = .failed
                record.lastSyncError = message
            case .transient(let message):
                record.recordPushFailure(error: message, at: clock())
            case .notConfigured:
                record.recordPushFailure(error: "gateway not configured", at: clock())
            case .unauthorized:
                record.syncState = .pending
            }
        } catch {
            record.recordPushFailure(error: error.localizedDescription, at: clock())
        }
        try? container.mainContext.save()
    }

    private func applyPushResult<R: SyncStatusStorable>(
        _ result: CloudMutationResult,
        to record: R,
        table: CloudTable,
        payload: [String: JSONValue]
    ) async {
        switch result {
        case .applied(let version, let revision):
            record.recordSyncSuccess(serverVersion: version ?? "", serverRevision: revision)
        case .rejected(let remote):
            await resolveRejectedPush(record, table: table, payload: payload, remote: remote)
        }
    }

    /// A rejected push (revision mismatch, or a unique-violation insert
    /// collision) is resolved against the *freshly fetched* remote row —
    /// never by re-sending blindly (see supabase/README "Conflict strategy"):
    ///
    /// * Remote absent → our insert never landed after all; re-insert.
    /// * Remote tombstoned and this is not an explicit restore → the delete
    ///   wins; the stale local edit is dropped and the tombstone adopted,
    ///   so a stale pending update can never resurrect a deleted row.
    /// * Remote tombstoned + queued explicit restore → retry on the
    ///   remote's current revision; restoring is the only operation
    ///   allowed to clear a tombstone.
    /// * Both live and the remote already carries exactly our payload →
    ///   the accepted version's response was simply lost; adopt its tokens.
    /// * Both live and content differs → genuine concurrent whole-row edit:
    ///   **preserve the conflict** (both versions kept, remote becomes the
    ///   recorded base) instead of overwriting; the row leaves the push
    ///   queue until `resolveConflict` is called. Nothing is ever updated
    ///   unguarded.
    private func resolveRejectedPush<R: SyncStatusStorable>(
        _ record: R,
        table: CloudTable,
        payload: [String: JSONValue],
        remote: CloudRow?
    ) async {
        guard let remote else {
            record.baseVersion = nil
            record.baseRevision = nil
            do {
                let retry = try await gateway.insert(table: table, id: record.id, values: payload)
                switch retry {
                case .applied(let version, let revision):
                    record.recordSyncSuccess(serverVersion: version ?? "", serverRevision: revision)
                case .rejected(let raced):
                    if let raced {
                        preserveConflict(record, remote: raced, payload: payload)
                    } else {
                        requeue(record, against: nil, note: "insert-after-missing rejected")
                    }
                }
            } catch {
                record.recordPushFailure(
                    error: "insert-after-missing: \(error.localizedDescription)", at: clock()
                )
            }
            return
        }

        if remote.isDeleted, !record.pendingReactivation {
            let resurrectedOwnDelete = record.deletedAt != nil
            softDelete(record, adopting: remote)
            record.lastSyncError = resurrectedOwnDelete ? nil : "remote_delete_wins"
            return
        }

        if !remote.isDeleted, Self.payloadMatches(payload, remote: remote) {
            // The cloud already holds exactly our content (e.g. an earlier
            // accepted write whose response was lost). Adopt its tokens.
            record.recordSyncSuccess(serverVersion: remote.version, serverRevision: remote.revision)
            return
        }

        if remote.isDeleted {
            // Explicit restore racing another write: one guarded retry on
            // the remote's current revision; restoring is the only
            // operation allowed to clear a tombstone.
            do {
                let retry = try await gateway.update(
                    table: table, id: record.id, values: payload, baseRevision: remote.revision
                )
                switch retry {
                case .applied(let version, let revision):
                    record.recordSyncSuccess(serverVersion: version ?? "", serverRevision: revision)
                case .rejected(let raced):
                    if let raced {
                        preserveConflict(record, remote: raced, payload: payload)
                    } else {
                        requeue(record, against: nil, note: "restore retry raced")
                    }
                }
            } catch {
                record.recordPushFailure(error: error.localizedDescription, at: clock())
            }
            return
        }

        // Both live, content differs: never silently overwrite the newer
        // cloud version with this device's stale edit. Preserve both.
        preserveConflict(record, remote: remote, payload: payload)
    }

    /// Keeps both versions of a whole-row conflict. The record's columns
    /// remain the local ("mine") version, `conflictTheirsJSON` mirrors the
    /// remote one, and the remote tokens become the recorded base — the
    /// cloud version is canonical until `resolveConflict` says otherwise.
    /// The row drops out of the push queue; no automatic write follows.
    private func preserveConflict<R: SyncStatusStorable>(
        _ record: R, remote: CloudRow, payload: [String: JSONValue]?
    ) {
        // An identical payload is a lost response, not a conflict.
        if let payload, Self.payloadMatches(payload, remote: remote) {
            record.recordSyncSuccess(serverVersion: remote.version, serverRevision: remote.revision)
            return
        }
        record.conflictTheirsJSON = SyncConflictPayload.encode(remote.values)
        record.conflictDetectedAt = clock()
        record.baseVersion = remote.version
        record.baseRevision = remote.revision
        record.syncState = .conflicted
        record.syncAttempts = 0
        record.nextRetryAt = nil
        record.pendingReactivation = false
        record.lastSyncError = "revision_conflict_preserved"
    }

    /// Whether the remote row already carries exactly this payload's
    /// content. Identity and server-normalized columns are excluded; the
    /// comparison covers every content field the client controls.
    static func payloadMatches(_ payload: [String: JSONValue], remote: CloudRow) -> Bool {
        let serverNormalized: Set<String> = ["createdAt"]
        for (key, value) in payload where !serverNormalized.contains(key) {
            guard remote.values[key] == value else { return false }
        }
        return true
    }

    /// Lost another race before the retry landed: adopt the newest known
    /// remote tokens and stay queued so the next pass converges quickly.
    private func requeue<R: SyncStatusStorable>(
        _ record: R, against remote: CloudRow?, note: String
    ) {
        record.baseVersion = remote?.version
        record.baseRevision = remote?.revision
        record.syncState = .pending
        record.lastSyncError = note
    }

    /// Applies a remote tombstone locally: the row is hidden and marked
    /// synced at the remote tokens (its delete is already on the server).
    private func softDelete<R: SyncStatusStorable>(_ record: R, adopting row: CloudRow) {
        record.deletedAt = row.deletedDate ?? clock()
        record.recordSyncSuccess(serverVersion: row.version, serverRevision: row.revision)
    }

    /// Child rows may only travel once their journal exists remotely.
    private func pushChild<R: SyncStatusStorable>(
        _ record: R,
        table: CloudTable,
        payload: @MainActor (R, UUID, UUID) -> [String: JSONValue]?
    ) async {
        guard record.needsPush, !record.pushBlocked(until: clock()) else { return }
        // The journal link is stored on concrete record types; resolve it
        // through the by-id fetch below (all children carry `journal`).
        guard let journal = journalOwning(record) else {
            record.syncState = .failed
            record.lastSyncError = "journal link missing"
            try? container.mainContext.save()
            return
        }
        guard journal.syncState == .synced else { return } // deferred: parent pending/failed
        let journalId = journal.id
        await push(record, table: table) { child, uid in
            payload(child, uid, journalId)
        }
    }

    private func journalOwning(_ record: some SyncStatusStorable) -> JournalRecord? {
        switch record {
        case let note as NoteRecord: return note.journal
        case let snapshot as SnapshotRecord: return snapshot.journal
        case let review as HalfTimeReviewRecord: return review.journal
        case let review as PostMatchReviewRecord: return review.journal
        default: return nil
        }
    }

    // MARK: - Pull

    private func pullAll() async {
        for table in CloudTable.allCases { // journals first: enum order
            await pull(table)
        }
    }

    private func pull(_ table: CloudTable) async {
        while true {
            let cursor = loadCursor(table)
            let rows: [CloudRow]
            do {
                rows = try await gateway.fetch(table: table, since: cursor, limit: 200)
            } catch CloudGatewayError.unauthorized {
                return // auth-recovery trigger retries
            } catch {
                return // transient/permanent: resume from the same cursor later
            }
            for row in rows {
                applyRemote(row)
            }
            try? container.mainContext.save()
            guard let last = rows.last else { return }
            saveCursor(SyncCursor(version: last.version, rowId: last.id), for: table)
            if rows.count < 200 { return }
        }
    }

    // MARK: - Remote row application

    /// Pull policy (see supabase/README "Conflict strategy"):
    /// 1. Remote tombstone → the delete wins, always: it soft-deletes even
    ///    a row with unsynced local edits or a pending conflict (whose
    ///    stale push then converges through the same policy). The only
    ///    exception is a queued explicit restore, which clears the tombstone
    ///    on its push.
    /// 2. Local delete still queued → remote content never overwrites it;
    ///    the tombstone push lands (MVP precedence: deletes beat edits).
    /// 3. Row already in a conflict → the remote mirror and tokens are
    ///    refreshed to the newest cloud version; the preserved local content
    ///    waits untouched for explicit resolution.
    /// 4. Local unsynced edit + remote version different from the recorded
    ///    base → both sides changed independently: the conflict is
    ///    preserved (local content kept, remote mirrored and adopted as the
    ///    base). No clock-comparison silently drops either side.
    /// 5. Synced rows adopt newer remote versions and record the new tokens.
    private func applyRemote(_ row: CloudRow) {
        switch row.table {
        case .journals: applyRemoteJournal(row)
        case .notes: applyRemoteNote(row)
        case .snapshots: applyRemoteSnapshot(row)
        case .halfTimeReviews: applyRemoteHalfTimeReview(row)
        case .postMatchReviews: applyRemotePostMatchReview(row)
        }
    }

    private func applyRemoteJournal(_ row: CloudRow) {
        if let record = journalRecord(id: row.id) {
            applyRemoteRow(row, to: record) { Self.applyJournalColumns(from: row, to: record) }
            return
        }
        guard !row.isDeleted, // no local ghost rows for pure tombstones
              let record = Self.journalDraft(from: row, fallbackUserId: currentCloudUserID())
        else { return }
        container.mainContext.insert(record)
        markSynced(record, row)
    }

    private func applyRemoteNote(_ row: CloudRow) {
        if let record = noteRecord(id: row.id) {
            applyRemoteRow(row, to: record) {
                let journal = record.journal
                    ?? Self.uuid(row, "journalId").flatMap { journalRecord(id: $0) }
                guard let journal else { return false }
                return Self.applyNoteColumns(from: row, to: record, journal: journal)
            }
            return
        }
        guard !row.isDeleted,
              let journalId = Self.uuid(row, "journalId"),
              let journal = journalRecord(id: journalId)
        else { return } // parent journal absent locally (tombstoned or not yet pulled)
        guard let record = Self.noteDraft(from: row, journal: journal) else { return }
        container.mainContext.insert(record)
        markSynced(record, row)
    }

    private func applyRemoteSnapshot(_ row: CloudRow) {
        if let record = snapshotRecord(id: row.id) {
            applyRemoteRow(row, to: record) {
                let journal = record.journal
                    ?? Self.uuid(row, "journalId").flatMap { journalRecord(id: $0) }
                guard let journal else { return false }
                return Self.applySnapshotColumns(from: row, to: record, journal: journal)
            }
            return
        }
        guard !row.isDeleted,
              let journalId = Self.uuid(row, "journalId"),
              let journal = journalRecord(id: journalId)
        else { return }
        guard let record = Self.snapshotDraft(from: row, journal: journal) else { return }
        container.mainContext.insert(record)
        markSynced(record, row)
    }

    private func applyRemoteHalfTimeReview(_ row: CloudRow) {
        if let record = halfTimeReviewRecord(id: row.id) {
            applyRemoteRow(row, to: record) {
                let journal = record.journal
                    ?? Self.uuid(row, "journalId").flatMap { journalRecord(id: $0) }
                guard let journal else { return false }
                return Self.applyHalfTimeReviewColumns(from: row, to: record, journal: journal)
            }
            return
        }
        guard !row.isDeleted,
              let journalId = Self.uuid(row, "journalId"),
              let journal = journalRecord(id: journalId)
        else { return }
        guard let record = Self.halfTimeReviewDraft(from: row, journal: journal) else { return }
        container.mainContext.insert(record)
        markSynced(record, row)
    }

    private func applyRemotePostMatchReview(_ row: CloudRow) {
        if let record = postMatchReviewRecord(id: row.id) {
            applyRemoteRow(row, to: record) {
                let journal = record.journal
                    ?? Self.uuid(row, "journalId").flatMap { journalRecord(id: $0) }
                guard let journal else { return false }
                return Self.applyPostMatchReviewColumns(from: row, to: record, journal: journal)
            }
            return
        }
        guard !row.isDeleted,
              let journalId = Self.uuid(row, "journalId"),
              let journal = journalRecord(id: journalId)
        else { return }
        guard let record = Self.postMatchReviewDraft(from: row, journal: journal) else { return }
        container.mainContext.insert(record)
        markSynced(record, row)
    }

    private func applyRemoteRow<R: SyncStatusStorable>(
        _ row: CloudRow, to record: R, apply: () -> Bool
    ) {
        if row.isDeleted {
            guard !record.pendingReactivation else { return } // explicit local restore wins
            // Deletes beat edits (approved policy), but a preserved
            // conflict's remote mirror survives so the pair stays visible
            // to the resolution UI.
            let mirror = record.conflictTheirsJSON
            let detectedAt = record.conflictDetectedAt
            softDelete(record, adopting: row)
            record.conflictTheirsJSON = mirror
            record.conflictDetectedAt = detectedAt
            return
        }
        guard record.deletedAt == nil else { return } // queued local delete wins
        if record.syncState == .conflicted {
            // Already preserved: keep the local content untouched, but
            // track the newest cloud version as the (canonical) base so a
            // later `.local` resolution is guarded against it.
            guard record.baseVersion != row.version || record.baseRevision != row.revision else {
                return
            }
            record.conflictTheirsJSON = SyncConflictPayload.encode(row.values)
            record.baseVersion = row.version
            record.baseRevision = row.revision
            return
        }
        if record.needsPush {
            guard record.baseRevision != nil else {
                // Never confirmed remotely; this row is our own lost
                // insert response — the pending push will converge.
                return
            }
            guard record.baseVersion != row.version || record.baseRevision != row.revision else {
                return // remote unchanged since our base; the queued push is still valid
            }
            // Both sides changed independently since the shared base:
            // preserve both. The local edit stays in the columns, the
            // remote content is mirrored and adopted as the canonical
            // base; nothing is pushed or applied until explicit
            // resolution. No clock comparison silently drops either side.
            preserveConflict(record, remote: row, payload: nil)
            return
        }
        guard record.baseVersion != row.version || record.baseRevision != row.revision else {
            return // already at exactly this version
        }
        guard apply() else { return }
        markSynced(record, row)
    }

    private func markSynced<R: SyncStatusStorable>(_ record: R, _ row: CloudRow) {
        record.recordSyncSuccess(serverVersion: row.version, serverRevision: row.revision)
    }

    private func currentCloudUserID() -> UUID {
        auth?.syncUserID ?? local.currentUserId
    }

    // MARK: - Cursor storage

    private func loadCursor(_ table: CloudTable) -> SyncCursor? {
        let tableName = table.rawValue
        var descriptor = FetchDescriptor<SyncCursorRecord>(
            predicate: #Predicate { $0.tableName == tableName }
        )
        descriptor.fetchLimit = 1
        return try? container.mainContext.fetch(descriptor).first?.cursor
    }

    private func saveCursor(_ cursor: SyncCursor, for table: CloudTable) {
        let tableName = table.rawValue
        var descriptor = FetchDescriptor<SyncCursorRecord>(
            predicate: #Predicate { $0.tableName == tableName }
        )
        descriptor.fetchLimit = 1
        let record = (try? container.mainContext.fetch(descriptor).first) ?? nil
        let target = record ?? {
            let fresh = SyncCursorRecord(tableName: table.rawValue)
            container.mainContext.insert(fresh)
            return fresh
        }()
        target.cursor = cursor
        try? container.mainContext.save()
    }

    // MARK: - Local fetch helpers

    private var journalRecords: [JournalRecord] {
        (try? container.mainContext.fetch(FetchDescriptor<JournalRecord>())) ?? []
    }

    private func journalRecord(id: UUID) -> JournalRecord? {
        journalRecords.first { $0.id == id }
    }

    private func pendingJournals() -> [JournalRecord] {
        journalRecords
            .filter { $0.needsPush && !$0.pushBlocked(until: clock()) }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    private func noteRecord(id: UUID) -> NoteRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<NoteRecord>()))?
            .first { $0.id == id }
    }

    private func pendingNotes() -> [NoteRecord] {
        ((try? container.mainContext.fetch(FetchDescriptor<NoteRecord>())) ?? [])
            .filter { $0.needsPush && !$0.pushBlocked(until: clock()) }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    private func snapshotRecord(id: UUID) -> SnapshotRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<SnapshotRecord>()))?
            .first { $0.id == id }
    }

    private func pendingSnapshots() -> [SnapshotRecord] {
        ((try? container.mainContext.fetch(FetchDescriptor<SnapshotRecord>())) ?? [])
            .filter { $0.needsPush && !$0.pushBlocked(until: clock()) }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    private func halfTimeReviewRecord(id: UUID) -> HalfTimeReviewRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<HalfTimeReviewRecord>()))?
            .first { $0.id == id }
    }

    private func pendingHalfTimeReviews() -> [HalfTimeReviewRecord] {
        ((try? container.mainContext.fetch(FetchDescriptor<HalfTimeReviewRecord>())) ?? [])
            .filter { $0.needsPush && !$0.pushBlocked(until: clock()) }
    }

    private func postMatchReviewRecord(id: UUID) -> PostMatchReviewRecord? {
        (try? container.mainContext.fetch(FetchDescriptor<PostMatchReviewRecord>()))?
            .first { $0.id == id }
    }

    private func pendingPostMatchReviews() -> [PostMatchReviewRecord] {
        ((try? container.mainContext.fetch(FetchDescriptor<PostMatchReviewRecord>())) ?? [])
            .filter { $0.needsPush && !$0.pushBlocked(until: clock()) }
    }

    private func allSyncableRecords() -> [any SyncStatusStorable] {
        journalRecords
            + ((try? container.mainContext.fetch(FetchDescriptor<NoteRecord>())) ?? [])
            + ((try? container.mainContext.fetch(FetchDescriptor<SnapshotRecord>())) ?? [])
            + ((try? container.mainContext.fetch(FetchDescriptor<HalfTimeReviewRecord>())) ?? [])
            + ((try? container.mainContext.fetch(FetchDescriptor<PostMatchReviewRecord>())) ?? [])
    }

    /// Syncs the underlying local repository's identity with the current
    /// session (cheap no-op when unchanged).
    private func adoptActiveIdentity() {
        local.setActiveUserId(auth?.syncUserID)
    }
}

// MARK: - Connectivity trigger

/// Fires once per offline→online transition so queued work flushes the
/// moment the network returns.
@MainActor
final class ConnectivityWatcher {
    var onRestored: (@MainActor () -> Void)?
    private let monitor = NWPathMonitor()
    private var lastSatisfied = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if satisfied, !self.lastSatisfied { self.onRestored?() }
                self.lastSatisfied = satisfied
            }
        }
        monitor.start(queue: DispatchQueue(label: "tacticlog.connectivity.watcher", qos: .utility))
    }

    func stop() {
        monitor.cancel()
        started = false
    }
}

// MARK: - Sync lifecycle

/// Explicit lifecycle abstraction for the cloud sync engine. The app holds
/// an optional `SyncLifecycle` (nil in local-only builds) instead of a
/// repository protocol extension with silent no-op defaults, so a missing
/// sync implementation can never hide behind a no-op: if the environment
/// reports an engine, `startSyncLoop()` on it really runs.
@MainActor
protocol SyncLifecycle: AnyObject {
    var isSyncLoopStarted: Bool { get }
    /// Registers auth/foreground/connectivity triggers and runs the first pass.
    func startSyncLoop()
    /// Explicit pull+push request (pull-to-refresh, debug actions).
    func refreshFromCloud() async
}

extension SyncingJournalRepository: SyncLifecycle {
    var isSyncLoopStarted: Bool { syncLoopStarted }
}
