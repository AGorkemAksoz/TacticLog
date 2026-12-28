import Foundation
import SwiftData

/// Persistent sync status carried by every locally stored, cloud-backed row.
/// Stored as raw strings so SwiftData migrations stay lightweight.
enum SyncState: String {
    /// Local changes not yet accepted by the cloud (includes retry waits).
    case pending
    /// A push for this row is in flight.
    case syncing
    /// Cloud has this exact version; `baseVersion` is the server's
    /// authoritative `updated_at` for it.
    case synced
    /// Push failed and retries are exhausted for now; a sync pass or an
    /// explicit refresh retries it.
    case failed
}

/// Shared sync bookkeeping for all cloud-backed local records. The stored
/// members are declared per model (SwiftData does not persist inherited
/// macro storage reliably across versions); this protocol unifies access.
protocol SyncStatusStorable: AnyObject {
    var id: UUID { get }
    var createdAt: Date { get }
    var syncStateRaw: String { get set }
    var syncAttempts: Int { get set }
    var lastSyncError: String? { get set }
    /// Exact server `updated_at` text of the version the cloud last
    /// accepted (pull idempotence bookkeeping).
    var baseVersion: String? { get set }
    /// Server `revision` of that same version — the optimistic-concurrency
    /// token every guarded update is replayed with. Never client-supplied.
    var baseRevision: Int? { get set }
    var nextRetryAt: Date? { get set }
    /// Timestamp of the last local edit; the client-side "last write" used
    /// for last-write-wins comparisons.
    var updatedAt: Date { get set }
    /// Soft-delete tombstone. Set by an explicit delete; the row stays on
    /// disk (hidden from queries) until its tombstone is pushed.
    var deletedAt: Date? { get set }
    /// An explicit restore happened while the row is still queued: the next
    /// push may clear a remote tombstone. Ordinary updates never do.
    var pendingReactivation: Bool { get set }
}

extension SyncStatusStorable {
    var syncState: SyncState {
        get { SyncState(rawValue: syncStateRaw) ?? .pending }
        set { syncStateRaw = newValue.rawValue }
    }

    /// Cloud never saw this exact version (or rejected it) — it must be pushed.
    var needsPush: Bool { syncState == .pending || syncState == .failed }

    /// Marks a fresh local edit; the row re-enters the push queue.
    /// Never touches `deletedAt` / `pendingReactivation` — deletion state
    /// changes only through explicit delete/restore operations.
    func markLocalEdit(at date: Date = .now) {
        updatedAt = date
        syncState = .pending
        syncAttempts = 0
        lastSyncError = nil
        nextRetryAt = nil
    }

    /// Exponential backoff schedule for retryable push failures:
    /// 2s, 4s, 8s … capped at 10 minutes.
    func recordPushFailure(error: String, at date: Date = .now) {
        syncAttempts += 1
        lastSyncError = String(error.prefix(500))
        syncState = .pending
        let delay = min(600, pow(2.0, Double(min(syncAttempts, 10))))
        nextRetryAt = date.addingTimeInterval(delay)
    }

    /// `serverVersion`/`serverRevision` are the exact tokens returned by
    /// PostgREST for the accepted version. The revision is replayed as the
    /// optimistic-concurrency guard on the next update; a successful push
    /// always ends any pending reactivation.
    func recordSyncSuccess(serverVersion: String, serverRevision: Int?) {
        syncState = .synced
        syncAttempts = 0
        lastSyncError = nil
        nextRetryAt = nil
        baseVersion = serverVersion
        baseRevision = serverRevision
        pendingReactivation = false
    }

    func pushBlocked(until date: Date = .now) -> Bool {
        if syncState == .syncing { return true }
        if let nextRetryAt, nextRetryAt > date { return true }
        return false
    }
}

/// Compound (updated_at, id) cursor: one per table, per user. `version` is
/// the exact `updated_at` text returned by PostgREST, replayed verbatim in
/// the keyset filter so microsecond precision survives.
struct SyncCursor: Codable, Hashable {
    var version: String
    var rowId: UUID
}

/// SwiftData storage for sync cursors; keyed by table name.
@Model
final class SyncCursorRecord {
    @Attribute(.unique) var tableName: String
    var versionText: String?
    var rowIdString: String?

    init(tableName: String, versionText: String? = nil, rowId: UUID? = nil) {
        self.tableName = tableName
        self.versionText = versionText
        self.rowIdString = rowId?.uuidString
    }

    var cursor: SyncCursor? {
        get {
            guard let versionText, let uuidText = rowIdString, let rowId = UUID(uuidString: uuidText)
            else { return nil }
            return SyncCursor(version: versionText, rowId: rowId)
        }
        set {
            versionText = newValue?.version
            rowIdString = newValue?.rowId.uuidString
        }
    }
}
