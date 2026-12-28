import Foundation
import PostgREST
import Supabase

// Cloud sync wire layer for PostgREST (Postgres is the source of truth).
//
// Conventions mirroring `supabase/migrations`:
// * Rows carry server-managed `updated_at` (the pull cursor) and
//   `revision` (the optimistic-concurrency token; trigger-maintained).
//   Soft-delete `deleted_at` tombstones sync like normal rows.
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
    /// Exact server `updated_at` text (pull cursor component).
    let version: String
    /// Parsed `version` when representable, for ordering/LWW decisions.
    let versionDate: Date?
    /// Server-maintained row revision — the optimistic-concurrency token.
    let revision: Int?
    let deletedAt: String?
    let values: [String: JSONValue]

    var isDeleted: Bool { deletedAt != nil }
    var deletedDate: Date? { deletedAt.flatMap(SyncTimestamp.date(from:)) }
}

enum CloudMutationResult: Sendable {
    /// Row written; carries the server tokens of the accepted version.
    case applied(version: String?, revision: Int?)
    /// The mutation could not apply. `remote` is the current server row
    /// (freshly fetched, never our own payload): `nil` means the row does
    /// not exist remotely. Callers resolve against the actual remote state
    /// — nothing is ever re-sent blind.
    case rejected(remote: CloudRow?)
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
    /// A nil cursor fetches from the beginning of the table (the user's
    /// rows, per RLS), so a fresh device pulls everything.
    func fetch(table: CloudTable, since cursor: SyncCursor?, limit: Int) async throws -> [CloudRow]
    /// Single row by id including tombstones; nil when absent.
    func fetchRow(table: CloudTable, id: UUID) async throws -> CloudRow?
    /// Idempotent create. A unique violation on the client UUID means an
    /// earlier insert landed with its response lost; the current remote
    /// row is reported via `.rejected(remote:)` for policy-based recovery.
    func insert(table: CloudTable, id: UUID, values: [String: JSONValue]) async throws -> CloudMutationResult
    /// Update guarded by `baseRevision` (optimistic concurrency). Any
    /// mismatch never overwrites: the current remote row is reported via
    /// `.rejected(remote:)`, `nil` remote meaning the row vanished.
    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseRevision: Int?
    ) async throws -> CloudMutationResult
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
                .insert(Self.toColumnKeys(values), returning: .representation)
                .execute()
                .value
            let row = rows.first.flatMap { Self.row(from: $0, table: table) }
            return .applied(version: row?.version, revision: row?.revision)
        } catch let error as PostgrestError where error.code == "23505" {
            // Client-UUID key already present: an earlier insert landed but
            // its response was lost. Report the actual remote state; the
            // sync policy decides (never re-send blindly).
            return .rejected(remote: try? await fetchRow(table: table, id: id))
        } catch {
            throw Self.map(error)
        }
    }

    func update(
        table: CloudTable, id: UUID, values: [String: JSONValue], baseRevision: Int?
    ) async throws -> CloudMutationResult {
        var query = try client.from(table.rawValue)
            .update(Self.toColumnKeys(values), returning: .representation)
            .eq("id", value: id.uuidString)
        if let baseRevision {
            query = query.eq("revision", value: String(baseRevision))
        }
        do {
            let rows: [[String: JSONValue]] = try await query.execute().value
            if let row = rows.first.flatMap({ Self.row(from: $0, table: table) }) {
                return .applied(version: row.version, revision: row.revision)
            }
            // Zero rows: the revision moved (concurrent edit) or the row is
            // gone (insert never landed). Fetch the current state so the
            // caller can resolve against it.
            return .rejected(remote: try await fetchRow(table: table, id: id))
        } catch {
            throw Self.map(error)
        }
    }

    func fetchRow(table: CloudTable, id: UUID) async throws -> CloudRow? {
        do {
            let rows: [[String: JSONValue]] = try await client.from(table.rawValue)
                .select("*")
                .eq("id", value: id.uuidString)
                .limit(1)
                .execute()
                .value
            return rows.first.flatMap { Self.row(from: $0, table: table) }
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: Mapping

    /// supabase-swift's PostgREST layer passes dictionary keys through as
    /// column names verbatim (no key strategies), but the app layer speaks
    /// camelCase throughout. Translate at this boundary only; nested jsonb
    /// payloads are left untouched.
    static func toColumnKeys(_ values: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (key, value) in values {
            var snake = ""
            for character in key {
                if character.isUppercase {
                    snake.append("_")
                    snake.append(Character(character.lowercased()))
                } else {
                    snake.append(character)
                }
            }
            out[snake] = value
        }
        return out
    }

    static func toAppKeys(_ row: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (key, value) in row {
            var camel = ""
            var uppercaseNext = false
            for character in key {
                if character == "_" {
                    uppercaseNext = true
                } else {
                    camel.append(uppercaseNext ? Character(character.uppercased()) : character)
                    uppercaseNext = false
                }
            }
            out[camel] = value
        }
        return out
    }

    private static func row(from columns: [String: JSONValue], table: CloudTable) -> CloudRow? {
        let columns = toAppKeys(columns)
        guard
            let idText = string(columns["id"]),
            let id = UUID(uuidString: idText),
            let version = string(columns["updatedAt"])
        else { return nil }
        let revision: Int?
        if case .number(let value)? = columns["revision"] { revision = Int(value) }
        else { revision = nil }
        return CloudRow(
            table: table,
            id: id,
            version: version,
            versionDate: SyncTimestamp.date(from: version),
            revision: revision,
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
