import Foundation

// Column mapping between SwiftData local records and PostgREST payloads.
//
// Keys are camelCase; `SupabaseCloudGateway` translates them to snake_case
// column names on the wire and back on responses (supabase-swift's PostgREST
// layer performs no key conversion itself). Nested jsonb payloads (match
// snapshots, board payloads, player refs) pass through untouched.

extension SyncingJournalRepository {
    // MARK: Push payloads

    /// Deletion-state columns for a push. Ordinary edits send nothing for
    /// `deleted_at`, so a plain update can never clear a remote tombstone;
    /// only a pending delete (timestamp) or an explicit restore (null)
    /// writes the column.
    static func tombstoneValues(_ record: some SyncStatusStorable) -> [String: JSONValue] {
        if let deletedAt = record.deletedAt {
            return ["deletedAt": .string(SyncTimestamp.string(for: deletedAt))]
        }
        if record.pendingReactivation {
            return ["deletedAt": .null]
        }
        return [:]
    }

    static func journalValues(_ record: JournalRecord, userId: UUID) -> [String: JSONValue]? {
        guard let snapshot = jsonValue(from: record.matchSnapshotData) else { return nil }
        var values: [String: JSONValue] = [
            "id": .string(record.id.uuidString),
            "userId": .string(userId.uuidString),
            "fixtureId": .number(Double(record.fixtureId)),
            "provider": .string(record.providerRaw),
            "analysisStatus": .string(record.analysisStatusRaw),
            "currentPhase": .string(record.currentPhaseRaw),
            "matchSnapshot": snapshot,
            "createdAt": .string(SyncTimestamp.string(for: record.createdAt)),
        ]
        values.merge(tombstoneValues(record)) { current, _ in current }
        return values
    }

    static func noteValues(_ record: NoteRecord, userId: UUID, journalId: UUID) -> [String: JSONValue]? {
        var values: [String: JSONValue] = baseValues(
            id: record.id, journalId: journalId, userId: userId, createdAt: record.createdAt
        )
        values.merge(tombstoneValues(record)) { current, _ in current }
        values["minute"] = record.minute.map { .number(Double($0)) } ?? .null
        values["addedTime"] = record.addedTime.map { .number(Double($0)) } ?? .null
        values["category"] = .string(record.categoryRaw)
        values["tags"] = .array(record.tagsRaw.map { .string($0) })
        values["teamSide"] = .string(record.teamRefRaw)
        values["playerRef"] = record.playerRefData.flatMap { jsonValue(from: $0) } ?? .null
        values["content"] = .string(record.content)
        return values
    }

    static func snapshotValues(
        _ record: SnapshotRecord, userId: UUID, journalId: UUID
    ) -> [String: JSONValue]? {
        guard let payload = jsonValue(from: record.payloadData) else { return nil }
        var values = baseValues(
            id: record.id, journalId: journalId, userId: userId, createdAt: record.createdAt
        )
        values.merge(tombstoneValues(record)) { current, _ in current }
        values["teamSide"] = .string(record.teamSideRaw)
        values["minute"] = record.minute.map { .number(Double($0)) } ?? .null
        values["addedTime"] = record.addedTime.map { .number(Double($0)) } ?? .null
        values["gamePhase"] = .string(record.phaseRaw)
        // The `formation` column is an indexable copy of the payload's
        // label, always written from the payload so the two stay aligned.
        values["formation"] = formationLabel(from: payload).map { .string($0) } ?? .null
        values["payload"] = payload
        values["description"] = record.note.map { .string($0) } ?? .null
        return values
    }

    /// `SnapshotPayload.formationLabel` read off the encoded payload JSON.
    static func formationLabel(from payload: JSONValue) -> String? {
        if case .object(let object) = payload, case .string(let label)? = object["formationLabel"] {
            return label
        }
        return nil
    }

    static func halfTimeReviewValues(
        _ record: HalfTimeReviewRecord, userId: UUID, journalId: UUID
    ) -> [String: JSONValue]? {
        guard
            let problems = jsonValue(from: record.problemsData),
            let expectations = jsonValue(from: record.expectationsData)
        else { return nil }
        var values = baseValues(
            id: record.id, journalId: journalId, userId: userId, createdAt: record.createdAt
        )
        values.merge(tombstoneValues(record)) { current, _ in current }
        values["homeAssessment"] = record.homeAssessmentData.flatMap { jsonValue(from: $0) } ?? .null
        values["awayAssessment"] = record.awayAssessmentData.flatMap { jsonValue(from: $0) } ?? .null
        values["problems"] = problems
        values["expectations"] = expectations
        return values
    }

    static func postMatchReviewValues(
        _ record: PostMatchReviewRecord, userId: UUID, journalId: UUID
    ) -> [String: JSONValue]? {
        guard
            let keySnapshotIds = jsonValue(from: record.keySnapshotIdsData),
            let playerObservations = jsonValue(from: record.playerObservationsData)
        else { return nil }
        var values = baseValues(
            id: record.id, journalId: journalId, userId: userId, createdAt: record.createdAt
        )
        values.merge(tombstoneValues(record)) { current, _ in current }
        values["overview"] = record.overview.map { .string($0) } ?? .null
        values["keySnapshotIds"] = keySnapshotIds
        values["playerObservations"] = playerObservations
        values["finalAssessment"] = record.finalAssessment.map { .string($0) } ?? .null
        values["completedAt"] = record.completedAt.map { .string(SyncTimestamp.string(for: $0)) } ?? .null
        return values
    }

    private static func baseValues(
        id: UUID, journalId: UUID, userId: UUID, createdAt: Date
    ) -> [String: JSONValue] {
        [
            "id": .string(id.uuidString),
            "journalId": .string(journalId.uuidString),
            "userId": .string(userId.uuidString),
            "createdAt": .string(SyncTimestamp.string(for: createdAt)),
        ]
    }

    // MARK: Remote row → local drafts / updates

    static func journalDraft(from row: CloudRow, fallbackUserId: UUID) -> JournalRecord? {
        guard
            let fixtureId = integerValue(row, "fixtureId"),
            let status = text(row, "analysisStatus"),
            let phase = text(row, "currentPhase"),
            let snapshotData = data(from: row.values["matchSnapshot"]),
            let createdAt = date(row, "createdAt")
        else { return nil }
        return JournalRecord(
            id: row.id,
            userId: uuid(row, "userId") ?? fallbackUserId,
            fixtureId: fixtureId,
            providerRaw: text(row, "provider") ?? MatchDataProviderID.apiFootball.rawValue,
            analysisStatusRaw: status,
            currentPhaseRaw: phase,
            createdAt: createdAt,
            updatedAt: row.versionDate ?? createdAt,
            matchSnapshotData: snapshotData
        )
    }

    @discardableResult
    static func applyJournalColumns(from row: CloudRow, to record: JournalRecord) -> Bool {
        guard
            let fixtureId = integerValue(row, "fixtureId"),
            let status = text(row, "analysisStatus"),
            let phase = text(row, "currentPhase"),
            let snapshotData = data(from: row.values["matchSnapshot"])
        else { return false }
        record.fixtureId = fixtureId
        record.providerRaw = text(row, "provider") ?? record.providerRaw
        record.analysisStatusRaw = status
        record.currentPhaseRaw = phase
        record.matchSnapshotData = snapshotData
        record.userId = uuid(row, "userId") ?? record.userId
        record.updatedAt = row.versionDate ?? record.updatedAt
        return true
    }

    static func noteDraft(from row: CloudRow, journal: JournalRecord) -> NoteRecord? {
        guard
            let category = text(row, "category"),
            let content = text(row, "content"),
            let createdAt = date(row, "createdAt")
        else { return nil }
        let record = NoteRecord(
            id: row.id,
            minute: integerValue(row, "minute"),
            addedTime: integerValue(row, "addedTime"),
            categoryRaw: category,
            tagsRaw: stringArray(row, "tags") ?? [],
            teamRefRaw: text(row, "teamSide") ?? "both",
            playerRefData: data(from: row.values["playerRef"]),
            content: content,
            createdAt: createdAt
        )
        record.journal = journal
        record.updatedAt = row.versionDate ?? createdAt
        return record
    }

    @discardableResult
    static func applyNoteColumns(
        from row: CloudRow, to record: NoteRecord, journal: JournalRecord
    ) -> Bool {
        guard
            let category = text(row, "category"),
            let content = text(row, "content")
        else { return false }
        record.minute = integerValue(row, "minute")
        record.addedTime = integerValue(row, "addedTime")
        record.categoryRaw = category
        record.tagsRaw = stringArray(row, "tags") ?? []
        record.teamRefRaw = text(row, "teamSide") ?? "both"
        record.playerRefData = data(from: row.values["playerRef"])
        record.content = content
        record.journal = journal
        record.updatedAt = row.versionDate ?? record.updatedAt
        return true
    }

    static func snapshotDraft(from row: CloudRow, journal: JournalRecord) -> SnapshotRecord? {
        guard
            let teamSide = text(row, "teamSide"),
            let gamePhase = text(row, "gamePhase"),
            let payloadData = data(from: row.values["payload"]),
            let createdAt = date(row, "createdAt")
        else { return nil }
        let record = SnapshotRecord(
            id: row.id,
            teamSideRaw: teamSide,
            minute: integerValue(row, "minute"),
            addedTime: integerValue(row, "addedTime"),
            phaseRaw: gamePhase,
            payloadData: payloadData,
            note: text(row, "description"),
            createdAt: createdAt
        )
        record.journal = journal
        record.updatedAt = row.versionDate ?? createdAt
        return record
    }

    @discardableResult
    static func applySnapshotColumns(
        from row: CloudRow, to record: SnapshotRecord, journal: JournalRecord
    ) -> Bool {
        guard
            let teamSide = text(row, "teamSide"),
            let gamePhase = text(row, "gamePhase"),
            let payloadData = data(from: row.values["payload"])
        else { return false }
        record.teamSideRaw = teamSide
        record.minute = integerValue(row, "minute")
        record.addedTime = integerValue(row, "addedTime")
        record.phaseRaw = gamePhase
        record.payloadData = payloadData
        record.note = text(row, "description")
        record.journal = journal
        record.updatedAt = row.versionDate ?? record.updatedAt
        return true
    }

    static func halfTimeReviewDraft(
        from row: CloudRow, journal: JournalRecord
    ) -> HalfTimeReviewRecord? {
        guard
            let problems = data(from: row.values["problems"] ?? .array([])),
            let expectations = data(from: row.values["expectations"] ?? .array([])),
            let createdAt = date(row, "createdAt")
        else { return nil }
        let record = HalfTimeReviewRecord(
            id: row.id,
            homeAssessmentData: data(from: row.values["homeAssessment"]),
            awayAssessmentData: data(from: row.values["awayAssessment"]),
            problemsData: problems,
            expectationsData: expectations,
            createdAt: createdAt
        )
        record.journal = journal
        record.updatedAt = row.versionDate ?? createdAt
        return record
    }

    @discardableResult
    static func applyHalfTimeReviewColumns(
        from row: CloudRow, to record: HalfTimeReviewRecord, journal: JournalRecord
    ) -> Bool {
        guard
            let problems = data(from: row.values["problems"] ?? .array([])),
            let expectations = data(from: row.values["expectations"] ?? .array([]))
        else { return false }
        record.homeAssessmentData = data(from: row.values["homeAssessment"])
        record.awayAssessmentData = data(from: row.values["awayAssessment"])
        record.problemsData = problems
        record.expectationsData = expectations
        record.journal = journal
        record.updatedAt = row.versionDate ?? record.updatedAt
        return true
    }

    static func postMatchReviewDraft(
        from row: CloudRow, journal: JournalRecord
    ) -> PostMatchReviewRecord? {
        guard
            let keySnapshotIds = data(from: row.values["keySnapshotIds"] ?? .array([])),
            let playerObservations = data(from: row.values["playerObservations"] ?? .array([])),
            let createdAt = date(row, "createdAt")
        else { return nil }
        let record = PostMatchReviewRecord(
            id: row.id,
            overview: text(row, "overview"),
            keySnapshotIdsData: keySnapshotIds,
            playerObservationsData: playerObservations,
            finalAssessment: text(row, "finalAssessment"),
            completedAt: date(row, "completedAt"),
            createdAt: createdAt
        )
        record.journal = journal
        record.updatedAt = row.versionDate ?? createdAt
        return record
    }

    @discardableResult
    static func applyPostMatchReviewColumns(
        from row: CloudRow, to record: PostMatchReviewRecord, journal: JournalRecord
    ) -> Bool {
        guard
            let keySnapshotIds = data(from: row.values["keySnapshotIds"] ?? .array([])),
            let playerObservations = data(from: row.values["playerObservations"] ?? .array([]))
        else { return false }
        record.overview = text(row, "overview")
        record.keySnapshotIdsData = keySnapshotIds
        record.playerObservationsData = playerObservations
        record.finalAssessment = text(row, "finalAssessment")
        record.completedAt = date(row, "completedAt")
        record.journal = journal
        record.updatedAt = row.versionDate ?? record.updatedAt
        return true
    }

    // MARK: JSONValue plumbing

    static func jsonValue(from data: Data) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// `nil` for missing/JSON-null values, encoded bytes otherwise.
    static func data(from value: JSONValue?) -> Data? {
        guard let value, !isJSONNull(value) else { return nil }
        return try? JSONEncoder().encode(value)
    }

    private static func isJSONNull(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }

    static func text(_ row: CloudRow, _ key: String) -> String? {
        if case .string(let value)? = row.values[key] { return value }
        return nil
    }

    static func uuid(_ row: CloudRow, _ key: String) -> UUID? {
        text(row, key).flatMap(UUID.init(uuidString:))
    }

    static func integerValue(_ row: CloudRow, _ key: String) -> Int? {
        if case .number(let value)? = row.values[key] { return Int(value) }
        return nil
    }

    static func stringArray(_ row: CloudRow, _ key: String) -> [String]? {
        if case .array(let items)? = row.values[key] {
            return items.compactMap { if case .string(let text) = $0 { text } else { nil } }
        }
        return nil
    }

    static func date(_ row: CloudRow, _ key: String) -> Date? {
        text(row, key).flatMap(SyncTimestamp.date(from:))
    }
}
