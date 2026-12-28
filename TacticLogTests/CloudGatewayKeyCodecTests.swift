import Testing
import Foundation
@testable import TacticLog

/// supabase-swift's PostgREST layer does no key conversion; the gateway must
/// translate camelCase app keys to snake_case columns and back itself
/// (caught live: PGRST204 on 'analysisStatus').
@Suite("Cloud gateway key codec")
struct CloudGatewayKeyCodecTests {
    @Test("push keys become real column names")
    func pushKeysMapToColumns() {
        let values: [String: JSONValue] = [
            "userId": .string("u"),
            "fixtureId": .number(1),
            "analysisStatus": .string("in_progress"),
            "currentPhase": .string("pre_match"),
            "matchSnapshot": .object(["nested_key": .number(1)]),
            "deletedAt": .null,
            "id": .string("x"),
            "addedTime": .number(3),
            "teamSide": .string("home"),
            "playerRef": .null,
            "homeAssessment": .null,
            "keySnapshotIds": .array([]),
        ]
        let mapped = SupabaseCloudGateway.toColumnKeys(values)
        #expect(Set(mapped.keys) == [
            "user_id", "fixture_id", "analysis_status", "current_phase",
            "match_snapshot", "deleted_at", "id", "added_time", "team_side",
            "player_ref", "home_assessment", "key_snapshot_ids",
        ])
        // Nested jsonb is untouched.
        #expect(mapped["matchSnapshot"] == nil)
        #expect(mapped["match_snapshot"] == .object(["nested_key": .number(1)]))
    }

    @Test("response columns become app keys")
    func responseKeysMapToApp() {
        let row: [String: JSONValue] = [
            "id": .string("x"),
            "updated_at": .string("2026-12-28T12:00:00Z"),
            "deleted_at": .null,
            "match_snapshot": .object(["a": .number(1)]),
            "revision": .number(4),
        ]
        let mapped = SupabaseCloudGateway.toAppKeys(row)
        #expect(mapped["updatedAt"] == .string("2026-12-28T12:00:00Z"))
        #expect(mapped["deletedAt"] == .null)
        #expect(mapped["matchSnapshot"] == .object(["a": .number(1)]))
        #expect(mapped["revision"] == .number(4))
        #expect(mapped["id"] == .string("x"))
    }

    @Test("single-word and already-matching keys pass through both ways")
    func identityKeys() {
        let values: [String: JSONValue] = ["id": .number(1), "content": .string("c"), "tags": .array([])]
        #expect(SupabaseCloudGateway.toColumnKeys(values) == values)
        #expect(SupabaseCloudGateway.toAppKeys(values) == values)
    }
}
