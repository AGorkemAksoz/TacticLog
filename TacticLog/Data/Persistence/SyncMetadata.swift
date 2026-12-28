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
    var baseVersion: String? { get set }
    var nextRetryAt: Date? { get set }
    /// Timestamp of the last local edit; the client-side "last write" used
    /// for last-write-wins comparisons.
    var updatedAt: Date { get set }
}

extension SyncStatusStorable {
    var syncState: SyncState {
        get { SyncState(rawValue: syncStateRaw) ?? .pending }
        set { syncStateRaw = newValue.rawValue }
    }

    /// Cloud never saw this exact version (or rejected it) — it must be pushed.
    var needsPush: Bool { syncState == .pending || syncState == .failed }

    /// Marks a fresh local edit; the row re-enters the push queue.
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

    /// `serverVersion` is the exact `updated_at` text returned by PostgREST;
    /// stored verbatim and replayed as the optimistic-concurrency filter.
    func recordSyncSuccess(serverVersion: String) {
        syncState = .synced
        syncAttempts = 0
        lastSyncError = nil
        nextRetryAt = nil
        baseVersion = serverVersion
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
