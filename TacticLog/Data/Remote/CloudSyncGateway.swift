import Foundation
import PostgREST
import Supabase

// Cloud sync wire layer for PostgREST (Postgres is the source of truth).
//
// Conventions mirroring `supabase/migrations`:
// * Rows carry server-managed `updated_at` (the sync cursor + optimistic
//   concurrency token) and soft-delete `deleted_at` tombstones.
// * The compound keyset filter `(updated_at, id) > (cursor)` is expressed
//   as the PostgREST OR-composition
//   `updated_at.gt.V , and(updated_at.eq.V, id.gt.UUID)` — equivalent to a
//   row-value comparison and fully index-backed.
// * `updated_at` values cross the wire as opaque exact server text; they
//   are compared/replayed verbatim, never re-serialized (microsecond
//   precision must survive).
// * Request/response dictionaries travel as `[String: JSONValue]` through
//   the SDK's supabase-configured codecs, which map snake_case columns to
//   camelCase keys symmetrically on both directions (payloads round-trip).

/// Cloud tables participating in journal sync, in push dependency order.
enum CloudTable: String, CaseIterable, Sendable {
    case journals = "match_journals"
    case notes = "match_notes"
    case snapshots = "tactical_snapshots"
    case halfTimeReviews = "half_time_reviews"
    case postMatchReviews = "post_match_reviews"
}

/// One cloud row decoded from PostgREST: identity, sync tokens and the
/// remaining columns as camelCase JSON (SDK key strategy applied).
struct CloudRow: Sendable {
    let table: CloudTable
    let id: UUID
    /// Exact server `updated_at` text.
    let version: String
    /// Parsed `version` when representable, for ordering/LWW decisions.
    let versionDate: Date?
    let deletedAt: String?
    let values: [String: JSONValue]

    var isDeleted: Bool { deletedAt != nil }
}

struct CloudMutationResult: Equatable, Sendable {
    enum Outcome: Equatable {
        /// Row written (or re-activated after a remote tombstone).
        case applied
        /// The row exists remotely at a different `updated_at` than our
        /// base — a concurrent edit on another device.
        case versionConflict
        /// Conditional update matched nothing because the row does not
        /// exist remotely (insert never landed).
        case missingRemotely
    }

    let outcome: Outcome
    /// Server `updated_at` of the accepted version when `.applied`.
    let version: String?
}

enum CloudGatewayError: Error, Equatable, Sendable {
    case notConfigured
    /// Session missing/expired/rejected — refresh auth, then retry.
    case unauthorized
    /// Retry with backoff: transport failure, 5xx, FK ordering races.
    case transient(String)
    /// Retrying cannot help: validation or unexpected schema state.
    case permanent(String)
}

protocol CloudSyncGateway: Sendable {
    /// One keyset page of rows changed since `cursor`, oldest first.
    func fetch(table: CloudTable, since cursor: SyncCursor?, limit: Int) async throws -> [CloudRow]
    /// Idempotent create; a unique-violation on `id` falls back to update
    /// (the previous response was lost, the row already exists).
    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult
    /// Update guarded by `baseVersion` (optimistic concurrency). A nil or
    /// mismatched version never overwrites: `.versionConflict` /
    /// `.missingRemotely` is reported instead.
    func update(table: CloudTable, id: UUID, values: [String: JSONValue], baseVersion: String?) async throws -> CloudMutationResult
}

// MARK: - Supabase implementation

/// PostgREST-backed gateway. RLS scopes every query to `auth.uid()`, so no
/// explicit `user_id` filter is required; requests run with the shared
/// SupabaseClient session token.
struct SupabaseCloudGateway: CloudSyncGateway {
    let client: SupabaseClient
    var pageSize: Int = 200

    func fetch(table: CloudTable, since cursor: SyncCursor?, limit: Int) async throws -> [CloudRow] {
        var filter = client.from(table.rawValue).select("*")
        if let cursor {
            // (updated_at, id) > (cursor.version, cursor.rowId)
            filter = filter.or(
                "updated_at.gt.\(cursor.version),and(updated_at.eq.\(cursor.version),id.gt.\(cursor.rowId.uuidString))"
            )
        }
        do {
            let rows: [[String: JSONValue]] = try await filter
                .order("updated_at")
                .order("id")
                .limit(min(max(limit, 1), pageSize))
                .execute()
                .value
            return rows.compactMap { Self.row(from: $0, table: table) }
        } catch {
            throw Self.map(error)
        }
    }

    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult {
        do {
            let rows: [[String: JSONValue]] = try await client.from(table.rawValue)
                .insert(values, returning: .representation)
                .execute()
                .value
            return .init(outcome: .applied, version: rows.first.flatMap { Self.string($0["updatedAt"]) })
        } catch let error as PostgrestError where error.code == "23505" {
            // Client-UUID key already present: an earlier insert landed but
            // its response was lost. Re-send unconditionally (idempotent).
            return try await update(table: table, id: id, values: values, baseVersion: nil)
        } catch {
            throw Self.map(error)
        }
    }

    func update(table: CloudTable, id: UUID, values: [String: JSONValue], baseVersion: String?) async throws -> CloudMutationResult {
        var query = try client.from(table.rawValue)
            .update(values, returning: .representation)
            .eq("id", value: id.uuidString)
        if let baseVersion {
            query = query.eq("updated_at", value: baseVersion)
        }
        do {
            let rows: [[String: JSONValue]] = try await query.execute().value
            if let version = rows.first.flatMap({ Self.string($0["updatedAt"]) }) {
                return .init(outcome: .applied, version: version)
            }
            // Zero rows: either the version moved (concurrent edit) or the
            // row is gone (insert never landed). Distinguish with a probe.
            let present = try await exists(table: table, id: id)
            return .init(outcome: present ? .versionConflict : .missingRemotely, version: nil)
        } catch {
            throw Self.map(error)
        }
    }

    private func exists(table: CloudTable, id: UUID) async throws -> Bool {
        let rows: [[String: JSONValue]] = try await client.from(table.rawValue)
            .select("id")
            .eq("id", value: id.uuidString)
            .limit(1)
            .execute()
            .value
        return !rows.isEmpty
    }

    // MARK: Mapping

    private static func row(from columns: [String: JSONValue], table: CloudTable) -> CloudRow? {
        guard
            let idText = string(columns["id"]),
            let id = UUID(uuidString: idText),
            let version = string(columns["updatedAt"])
        else { return nil }
        return CloudRow(
            table: table,
            id: id,
            version: version,
            versionDate: SyncTimestamp.date(from: version),
            deletedAt: string(columns["deletedAt"]),
            values: columns
        )
    }

    static func string(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    static func map(_ error: Error) -> CloudGatewayError {
        if let syncError = error as? CloudGatewayError { return syncError }
        if let postgrest = error as? PostgrestError {
            let code = postgrest.code ?? ""
            let message = postgrest.message
            switch code {
            case "PGRST116": return .permanent(message)          // 0 rows where 1 expected
            case "PGRST301", "PGRST302": return .unauthorized     // JWT missing/expired/invalid
            case "23503", "40001", "40P01": return .transient(message) // FK order, serialization, deadlock
            case "22P02", "23514": return .permanent(message)     // bad input, CHECK violation
            default:
                let lowered = message.lowercased()
                if lowered.contains("jwt") || lowered.contains("token") || lowered.contains("jwt_expired") {
                    return .unauthorized
                }
                if lowered.contains("failed to fetch") || lowered.contains("network") || lowered.contains("timed out") {
                    return .transient(message)
                }
                // Postgres class 08 (connection) / 53 / 57 and 5xx HTTP map
                // to retryable; everything starting 5 or unknown is transient.
                return .transient("\(code) \(message)")
            }
        }
        // URLSession / decoding failures: transient by design (fail forward).
        return .transient(error.localizedDescription)
    }
}

// MARK: - Timestamp codec

/// Postgres `timestamptz` JSON codec. Only used for client-supplied
/// timestamps (`created_at`, `completed_at`); server `updated_at` strings
/// are kept verbatim.
enum SyncTimestamp {
    private static let withFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func string(for date: Date) -> String {
        withFractional.string(from: date)
    }

    static func date(from text: String) -> Date? {
        withFractional.date(from: text) ?? plain.date(from: text)
    }
}
