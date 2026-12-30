import Foundation
import SwiftData

/// SwiftData-backed repository used for guest mode.
/// All writes go to the on-device store; network sync is added in
/// Milestone 2 without changing the call sites.
@MainActor
final class LocalJournalRepository: JournalRepository {
    private let container: ModelContainer
    /// Stable identity for guest mode. Replaced by the Supabase user id
    /// once authentication is introduced.
    private let guestUserId: UUID
    /// Identity used for reads and writes. Stands in for `guestUserId` alone;
    /// `SyncingJournalRepository` switches it to the Supabase user id once a
    /// session exists (after claiming pre-session records).
    private var activeUserId: UUID

    init(container: ModelContainer) {
        self.container = container
        self.guestUserId = LocalJournalRepository.loadOrCreateGuestUserId()
        self.activeUserId = guestUserId
    }

    var currentUserId: UUID { activeUserId }

    /// Points reads/writes at another identity (`nil` restores the guest id).
    func setActiveUserId(_ userId: UUID?) {
        activeUserId = userId ?? guestUserId
    }

    /// Local device identity created before any cloud session existed.
    var localGuestUserId: UUID { guestUserId }

    // MARK: - Journal lifecycle

    func journal(forFixtureId fixtureId: Int) async throws -> MatchJournal? {
        try await journal(forFixtureId: fixtureId, provider: .apiFootball)
    }

    func journal(forFixtureId fixtureId: Int, provider: MatchDataProviderID) async throws -> MatchJournal? {
        let records = try fetchJournalRecords()
        guard let record = Self.record(matchingFixture: fixtureId, provider: provider, in: records)
        else { return nil }
        return try Self.domainJournal(from: record)
    }

    /// Exact-address lookup including linked references: a journal linked
    /// to (provider, fixture) answers the same as if that pair were its
    /// primary key.
    private static func record(
        matchingFixture fixtureId: Int,
        provider: MatchDataProviderID,
        in records: [JournalRecord]
    ) -> JournalRecord? {
        let key = FixtureRef(provider: provider, fixtureId: fixtureId).storageKey
        return records.first(where: {
            ($0.fixtureId == fixtureId && $0.providerRaw == provider.rawValue)
                || $0.linkedRefsRaw.contains(key)
        })
    }

    func journal(matching match: FootballMatch) async throws -> MatchJournal? {
        let context = container.mainContext
        let records = try fetchJournalRecords()
        if let exact = Self.record(
            matchingFixture: match.providerFixtureId, provider: match.provider, in: records) {
            return try Self.domainJournal(from: exact)
        }
        let candidates = records.filter { record in
            guard let info = try? JSONDecoder.tacticLog.decode(
                MatchSnapshotInfo.self, from: record.matchSnapshotData)
            else { return false }
            return MatchIdentity.isSameMatch(info, match)
        }
        // Zero misses; several is ambiguous — no link, no silent duplicate.
        guard candidates.count == 1, let record = candidates.first else { return nil }
        try Self.link(match, into: record)
        try context.save()
        return try Self.domainJournal(from: record)
    }

    /// Stores the newly seen (provider, fixture) address on the journal.
    /// Notes, snapshots and reviews are untouched; only the journal row's
    /// references and `updatedAt` move.
    private static func link(_ match: FootballMatch, into record: JournalRecord) {
        let key = FixtureRef(
            provider: match.provider, fixtureId: match.providerFixtureId).storageKey
        guard !record.linkedRefsRaw.contains(key) else { return }
        record.linkedRefsRaw.append(key)
        record.markLocalEdit()
    }

    @discardableResult
    func startAnalysis(for match: FootballMatch) async throws -> MatchJournal {
        let context = container.mainContext
        let records = try fetchJournalRecords()
        if let existing = Self.record(
            matchingFixture: match.providerFixtureId, provider: match.provider, in: records) {
            return try Self.domainJournal(from: existing)
        }
        // Same real match under the other provider's id: open the existing
        // journal (linking it) instead of creating a second one. Two or
        // more candidates is the pre-existing-duplicate case: report it
        // and leave every journal untouched.
        let candidates = records.filter { record in
            guard let info = try? JSONDecoder.tacticLog.decode(
                MatchSnapshotInfo.self, from: record.matchSnapshotData)
            else { return false }
            return MatchIdentity.isSameMatch(info, match)
        }
        if candidates.count > 1 {
            throw JournalRepositoryError.duplicateJournalsForMatch
        }
        if let linked = candidates.first {
            try Self.link(match, into: linked)
            try context.save()
            return try Self.domainJournal(from: linked)
        }

        let now = Date()
        let journalID = UUID()
        let snapshotInfo = MatchSnapshotInfo(match: match)
        let data: Data
        do {
            data = try JSONEncoder.tacticLog.encode(snapshotInfo)
        } catch {
            throw JournalRepositoryError.encodingFailed
        }

        let record = JournalRecord(
            id: journalID,
            userId: activeUserId,
            fixtureId: match.providerFixtureId,
            providerRaw: match.provider.rawValue,
            analysisStatusRaw: AnalysisStatus.inProgress.rawValue,
            currentPhaseRaw: AnalysisPhase.preMatch.rawValue,
            createdAt: now,
            updatedAt: now,
            matchSnapshotData: data
        )
        context.insert(record)
        try context.save()
        return MatchJournal(
            id: journalID,
            userId: activeUserId,
            fixtureId: match.providerFixtureId,
            provider: match.provider,
            createdAt: now,
            updatedAt: now
        )
    }

    func addNote(_ note: MatchNote) async throws {
        let context = container.mainContext
        guard let journal = try fetchJournalRecords().first(where: { $0.id == note.journalId }) else {
            throw JournalRepositoryError.journalNotFound(note.journalId)
        }
        var playerData: Data?
        if let playerRef = note.playerRef {
            do {
                playerData = try JSONEncoder.tacticLog.encode(playerRef)
            } catch {
                throw JournalRepositoryError.encodingFailed
            }
        }
        let record = NoteRecord(
            id: note.id,
            minute: note.minute,
            addedTime: note.addedTime,
            categoryRaw: note.category.rawValue,
            tagsRaw: note.additionalTags.map(\.rawValue),
            teamRefRaw: note.teamRef.rawValue,
            playerRefData: playerData,
            content: note.content,
            createdAt: note.createdAt
        )
        journal.notes.append(record)
        journal.markLocalEdit()
        try context.save()
    }

    func addSnapshot(_ snapshot: TacticalSnapshot) async throws {
        let context = container.mainContext
        guard let journal = try fetchJournalRecords().first(where: { $0.id == snapshot.journalId }) else {
            throw JournalRepositoryError.journalNotFound(snapshot.journalId)
        }
        let payloadData: Data
        do {
            payloadData = try JSONEncoder.tacticLog.encode(snapshot.payload)
        } catch {
            throw JournalRepositoryError.encodingFailed
        }
        let record = SnapshotRecord(
            id: snapshot.id,
            teamSideRaw: snapshot.teamSide.rawValue,
            minute: snapshot.minute,
            addedTime: snapshot.addedTime,
            phaseRaw: snapshot.phase.rawValue,
            payloadData: payloadData,
            note: snapshot.note,
            createdAt: snapshot.createdAt
        )
        journal.snapshots.append(record)
        journal.markLocalEdit()
        try context.save()
    }

    func updatePhase(_ phase: AnalysisPhase, for journalId: UUID) async throws {
        let context = container.mainContext
        guard let journal = try fetchJournalRecord(id: journalId) else {
            throw JournalRepositoryError.journalNotFound(journalId)
        }
        journal.currentPhaseRaw = phase.rawValue
        journal.markLocalEdit()
        try context.save()
    }

    func refreshSnapshot(for match: FootballMatch) async throws -> MatchJournal {
        let context = container.mainContext
        guard let record = Self.record(
            matchingFixture: match.providerFixtureId,
            provider: match.provider,
            in: try fetchJournalRecords()
        ) else {
            // No journal yet: creating one stores the same enriched snapshot.
            return try await startAnalysis(for: match)
        }
        let info = MatchSnapshotInfo(match: match)
        let data: Data
        do {
            data = try JSONEncoder.tacticLog.encode(info)
        } catch {
            throw JournalRepositoryError.encodingFailed
        }
        // Compare decoded values, not encoded bytes: the same logical
        // snapshot can serialize to different Data (key order, formatting,
        // rows written before fields existed), and rewriting those bytes
        // would re-dirty an unchanged row and push a pointless sync update
        // after every live poll.
        let unchanged = (try? JSONDecoder.tacticLog.decode(
            MatchSnapshotInfo.self, from: record.matchSnapshotData))
            == (try? JSONDecoder.tacticLog.decode(MatchSnapshotInfo.self, from: data))
        if !unchanged {
            record.matchSnapshotData = data
            record.markLocalEdit()
            try context.save()
        }
        return try Self.domainJournal(from: record)
    }

    func markCompleted(journalId: UUID) async throws {
        let context = container.mainContext
        guard let journal = try fetchJournalRecord(id: journalId) else {
            throw JournalRepositoryError.journalNotFound(journalId)
        }
        journal.analysisStatusRaw = AnalysisStatus.completed.rawValue
        journal.currentPhaseRaw = AnalysisPhase.postMatch.rawValue
        journal.markLocalEdit()
        try context.save()
    }

    func reopen(journalId: UUID) async throws {
        let context = container.mainContext
        guard let journal = try fetchJournalRecord(id: journalId) else {
            throw JournalRepositoryError.journalNotFound(journalId)
        }
        journal.analysisStatusRaw = AnalysisStatus.inProgress.rawValue
        journal.markLocalEdit()
        try context.save()
    }

    // MARK: - Queries

    func allEntries() async throws -> [JournalEntry] {
        let records = try fetchJournalRecords().sorted { $0.updatedAt > $1.updatedAt }
        return try records.map { record in
            let info: MatchSnapshotInfo
            do {
                info = try JSONDecoder.tacticLog.decode(MatchSnapshotInfo.self, from: record.matchSnapshotData)
            } catch {
                throw JournalRepositoryError.decodingFailed
            }
            return JournalEntry(
                journal: try Self.domainJournal(from: record),
                matchInfo: info,
                noteCount: record.notes.filter { $0.deletedAt == nil }.count,
                snapshotCount: record.snapshots.filter { $0.deletedAt == nil }.count
            )
        }
    }

    func notes(journalId: UUID) async throws -> [MatchNote] {
        guard let record = try fetchJournalRecord(id: journalId) else {
            throw JournalRepositoryError.journalNotFound(journalId)
        }
        return try record.notes
            .filter { $0.deletedAt == nil }
            .sorted { $0.createdAt < $1.createdAt }
            .map { try Self.domainNote(from: $0, journalId: journalId) }
    }

    func snapshots(journalId: UUID) async throws -> [TacticalSnapshot] {
        guard let record = try fetchJournalRecord(id: journalId) else {
            throw JournalRepositoryError.journalNotFound(journalId)
        }
        return try record.snapshots
            .filter { $0.deletedAt == nil }
            .sorted { $0.createdAt < $1.createdAt }
            .map { try Self.domainSnapshot(from: $0, journalId: journalId) }
    }

    func snapshot(id: UUID) async throws -> TacticalSnapshot? {
        let context = container.mainContext
        let descriptor = FetchDescriptor<SnapshotRecord>(predicate: #Predicate { $0.id == id })
        guard let record = try context.fetch(descriptor).first, record.deletedAt == nil else { return nil }
        guard let journalId = record.journal?.id else { return nil }
        return try Self.domainSnapshot(from: record, journalId: journalId)
    }

    // MARK: - Soft deletes and explicit restores

    func deleteJournal(id: UUID) async throws {
        guard let journal = try fetchJournalRecord(id: id) else {
            throw JournalRepositoryError.journalNotFound(id)
        }
        journal.deletedAt = Date()
        journal.pendingReactivation = false
        journal.markLocalEdit()
        // Children survive their parent's tombstone: restoring the journal
        // brings the full analysis back.
        try container.mainContext.save()
    }

    func deleteNote(id: UUID) async throws {
        let descriptor = FetchDescriptor<NoteRecord>(predicate: #Predicate { $0.id == id })
        guard let note = try container.mainContext.fetch(descriptor).first, note.deletedAt == nil else { return }
        note.deletedAt = Date()
        note.pendingReactivation = false
        note.markLocalEdit()
        try container.mainContext.save()
    }

    func deleteSnapshot(id: UUID) async throws {
        let descriptor = FetchDescriptor<SnapshotRecord>(predicate: #Predicate { $0.id == id })
        guard let snapshot = try container.mainContext.fetch(descriptor).first, snapshot.deletedAt == nil else { return }
        snapshot.deletedAt = Date()
        snapshot.pendingReactivation = false
        snapshot.markLocalEdit()
        try container.mainContext.save()
    }

    func restoreJournal(id: UUID) async throws {
        let descriptor = FetchDescriptor<JournalRecord>(predicate: #Predicate { $0.id == id })
        guard let journal = try container.mainContext.fetch(descriptor).first,
              journal.userId == activeUserId, journal.deletedAt != nil else { return }
        journal.deletedAt = nil
        journal.pendingReactivation = true
        journal.markLocalEdit()
        try container.mainContext.save()
    }

    func restoreNote(id: UUID) async throws {
        let descriptor = FetchDescriptor<NoteRecord>(predicate: #Predicate { $0.id == id })
        guard let note = try container.mainContext.fetch(descriptor).first, note.deletedAt != nil else { return }
        note.deletedAt = nil
        note.pendingReactivation = true
        note.markLocalEdit()
        try container.mainContext.save()
    }

    func restoreSnapshot(id: UUID) async throws {
        let descriptor = FetchDescriptor<SnapshotRecord>(predicate: #Predicate { $0.id == id })
        guard let snapshot = try container.mainContext.fetch(descriptor).first, snapshot.deletedAt != nil else { return }
        snapshot.deletedAt = nil
        snapshot.pendingReactivation = true
        snapshot.markLocalEdit()
        try container.mainContext.save()
    }

    // MARK: - Helpers

    private func fetchJournalRecords() throws -> [JournalRecord] {
        let currentUserID = activeUserId
        let descriptor = FetchDescriptor<JournalRecord>(
            predicate: #Predicate { $0.userId == currentUserID && $0.deletedAt == nil }
        )
        return try container.mainContext.fetch(descriptor)
    }

    private func fetchJournalRecord(id: UUID) throws -> JournalRecord? {
        try fetchJournalRecords().first { $0.id == id }
    }

    private static func domainJournal(from record: JournalRecord) throws -> MatchJournal {
        guard
            let status = AnalysisStatus(rawValue: record.analysisStatusRaw),
            let phase = AnalysisPhase(rawValue: record.currentPhaseRaw)
        else {
            throw JournalRepositoryError.decodingFailed
        }
        return MatchJournal(
            id: record.id,
            userId: record.userId,
            fixtureId: record.fixtureId,
            provider: MatchDataProviderID(rawValue: record.providerRaw) ?? .apiFootball,
            analysisStatus: status,
            currentPhase: phase,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            linkedRefs: record.linkedRefsRaw.compactMap(FixtureRef.init(storageKey:))
        )
    }

    private static func domainNote(from record: NoteRecord, journalId: UUID) throws -> MatchNote {
        guard let category = ObservationCategory(rawValue: record.categoryRaw),
              let teamRef = ObservedTeam(rawValue: record.teamRefRaw)
        else {
            throw JournalRepositoryError.decodingFailed
        }
        let tags = record.tagsRaw.compactMap { ObservationTag(rawValue: $0) }
        var playerRef: MatchNote.PlayerReference?
        if let data = record.playerRefData {
            do {
                playerRef = try JSONDecoder.tacticLog.decode(MatchNote.PlayerReference.self, from: data)
            } catch {
                throw JournalRepositoryError.decodingFailed
            }
        }
        return MatchNote(
            id: record.id,
            journalId: journalId,
            minute: record.minute,
            addedTime: record.addedTime,
            category: category,
            additionalTags: tags,
            teamRef: teamRef,
            playerRef: playerRef,
            content: record.content,
            createdAt: record.createdAt
        )
    }

    private static func domainSnapshot(from record: SnapshotRecord, journalId: UUID) throws -> TacticalSnapshot {
        guard
            let teamSide = TeamSide(rawValue: record.teamSideRaw),
            let phase = GamePhase(rawValue: record.phaseRaw)
        else {
            throw JournalRepositoryError.decodingFailed
        }
        let payload: SnapshotPayload
        do {
            payload = try JSONDecoder.tacticLog.decode(SnapshotPayload.self, from: record.payloadData)
        } catch {
            throw JournalRepositoryError.decodingFailed
        }
        return TacticalSnapshot(
            id: record.id,
            journalId: journalId,
            teamSide: teamSide,
            minute: record.minute,
            addedTime: record.addedTime,
            phase: phase,
            payload: payload,
            note: record.note,
            createdAt: record.createdAt
        )
    }

    private static func loadOrCreateGuestUserId() -> UUID {
        let key = "tacticlog.guest.userId"
        if let stored = UserDefaults.standard.string(forKey: key), let uuid = UUID(uuidString: stored) {
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: key)
        return uuid
    }
}

extension JSONEncoder {
    /// Shared encoder for persisted payloads: stable ISO8601 dates.
    static var tacticLog: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var tacticLog: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
