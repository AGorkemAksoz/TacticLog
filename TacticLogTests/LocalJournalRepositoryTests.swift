import Testing
import Foundation
import SwiftData
@testable import TacticLog

@MainActor
struct LocalJournalRepositoryTests {
    private func makeRepository() throws -> LocalJournalRepository {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        return LocalJournalRepository(container: container)
    }

    private func makeMatch(
        fixtureId: Int = 900_001,
        provider: MatchDataProviderID = .apiFootball
    ) -> FootballMatch {
        FootballMatch(
            providerFixtureId: fixtureId,
            provider: provider,
            homeTeam: Team(id: 1, name: "Arsenal", code: "ARS"),
            awayTeam: Team(id: 2, name: "Man City", code: "MCI"),
            competition: MockFootballData.premierLeague,
            kickoffDate: .now,
            status: .live(minute: nil, elapsed: 64),
            score: MatchScore(home: 1, away: 1)
        )
    }

    @Test("Starting an analysis creates exactly one journal per fixture")
    func noDuplicateJournals() async throws {
        let repository = try makeRepository()
        let match = makeMatch()

        let first = try await repository.startAnalysis(for: match)
        let second = try await repository.startAnalysis(for: match)

        #expect(first.id == second.id)
        let entries = try await repository.allEntries()
        #expect(entries.count == 1)
        #expect(first.analysisStatus == .inProgress)
        #expect(first.currentPhase == .preMatch)
    }

    @Test("the same fixture id under different providers is two journals")
    func journalsAreScopedPerProvider() async throws {
        let repository = try makeRepository()
        let afMatch = makeMatch()
        let hlMatch = makeMatch(fixtureId: 900_001, provider: .highlightly)

        let afJournal = try await repository.startAnalysis(for: afMatch)
        let hlJournal = try await repository.startAnalysis(for: hlMatch)

        #expect(afJournal.id != hlJournal.id, "id spaces must not collide")
        #expect(afJournal.provider == .apiFootball)
        #expect(hlJournal.provider == .highlightly)

        // Lookups stay in their own provider's id space.
        let found = try await repository.journal(forFixtureId: 900_001, provider: .highlightly)
        #expect(found?.id == hlJournal.id)
        let legacy = try await repository.journal(forFixtureId: 900_001)
        #expect(legacy?.id == afJournal.id, "the provider-less lookup keeps API-Football semantics")

        // The snapshot keeps the serving provider so My Journal can reopen
        // the fixture upstream later.
        let entries = try await repository.allEntries()
        let hlEntry = try #require(entries.first { $0.journal.id == hlJournal.id })
        #expect(hlEntry.matchInfo.provider == .highlightly)
    }

    @Test("Notes and snapshots persist with their journal and survive round-trip")
    func notesAndSnapshotsPersist() async throws {
        let repository = try makeRepository()
        let journal = try await repository.startAnalysis(for: makeMatch())

        let note = MatchNote(
            journalId: journal.id,
            minute: 58,
            category: .pressing,
            additionalTags: [.highPress, .halfSpace],
            teamRef: .home,
            playerRef: .init(playerId: 1008, name: "Ødegaard", shirtNumber: 8, side: .home),
            content: "Angled press on Dias' back-pass."
        )
        try await repository.addNote(note)

        let snapshot = TacticalSnapshot(
            journalId: journal.id,
            teamSide: .home,
            minute: 34,
            phase: .outOfPossession,
            payload: SnapshotPayload(
                formationLabel: "4-4-2",
                players: [PlacedPlayer(playerId: 1008, shirtNumber: 8, name: "Ødegaard", position: NormalizedPoint(x: 0.5, y: 0.4))],
                annotations: [.arrow(kind: .movement, points: [NormalizedPoint(x: 0.1, y: 0.2), NormalizedPoint(x: 0.3, y: 0.1)], colorHex: nil)]
            ),
            note: "Right flank switch"
        )
        try await repository.addSnapshot(snapshot)

        let loadedNotes = try await repository.notes(journalId: journal.id)
        #expect(loadedNotes == [note])

        let loadedSnapshots = try await repository.snapshots(journalId: journal.id)
        #expect(loadedSnapshots.count == 1)
        #expect(loadedSnapshots.first?.payload == snapshot.payload)
        #expect(loadedSnapshots.first?.phase == .outOfPossession)
        #expect(loadedSnapshots.first?.note == "Right flank switch")

        let entries = try await repository.allEntries()
        #expect(entries.first?.noteCount == 1)
        #expect(entries.first?.snapshotCount == 1)
        #expect(entries.first?.matchInfo.homeTeamName == "Arsenal")
    }

    @Test("Completed analyses can be reopened for editing")
    func completeAndReopen() async throws {
        let repository = try makeRepository()
        let journal = try await repository.startAnalysis(for: makeMatch())

        try await repository.markCompleted(journalId: journal.id)
        let reloadedCompleted = try await repository.journal(forFixtureId: 900_001)
        #expect(reloadedCompleted?.analysisStatus == .completed)
        #expect(reloadedCompleted?.currentPhase == .postMatch)

        try await repository.reopen(journalId: journal.id)
        let reopened = try await repository.journal(forFixtureId: 900_001)
        #expect(reopened?.analysisStatus == .inProgress)
    }

    @Test("Phase updates persist")
    func phaseUpdate() async throws {
        let repository = try makeRepository()
        let journal = try await repository.startAnalysis(for: makeMatch())
        try await repository.updatePhase(.firstHalf, for: journal.id)
        let reloaded = try await repository.journal(forFixtureId: 900_001)
        #expect(reloaded?.currentPhase == .firstHalf)
    }

    @Test("Journal snapshots capture provider status, score and venue; refresh keeps them current")
    func snapshotInfoTracksProviderData() async throws {
        let repository = try makeRepository()
        _ = try await repository.startAnalysis(for: makeMatch()) // live 64', 1-1
        var info = try #require(try await repository.allEntries().first?.matchInfo)
        #expect(info.statusRaw == "live")
        #expect(info.homeScore == 1 && info.awayScore == 1)
        #expect(info.competitionID == 39)

        // Full time arrives while the user is on the match screen; the
        // journal row must be able to show the final result later offline.
        let finished = FootballMatch(
            providerFixtureId: 900_001,
            provider: .apiFootball,
            homeTeam: Team(id: 1, name: "Arsenal", code: "ARS"),
            awayTeam: Team(id: 2, name: "Man City", code: "MCI"),
            competition: MockFootballData.premierLeague,
            kickoffDate: .now,
            status: .finished,
            score: MatchScore(home: 2, away: 1),
            venue: "Emirates Stadium"
        )
        try await repository.refreshSnapshot(for: finished)
        info = try #require(try await repository.allEntries().first?.matchInfo)
        #expect(info.statusRaw == "finished")
        #expect(info.homeScore == 2 && info.awayScore == 1)
        #expect(info.venue == "Emirates Stadium")
    }

    @Test("journal snapshots carry team ids and logo URLs")
    func snapshotCarriesTeamIdsAndLogos() async throws {
        let repository = try makeRepository()
        let match = FootballMatch(
            providerFixtureId: 900_010,
            provider: .apiFootball,
            homeTeam: Team(id: 40, name: "Tottenham", code: "TOT",
                           logoURL: URL(string: "https://media.example/teams/40.png")),
            awayTeam: Team(id: 51, name: "Brighton", code: "BHA"),
            competition: MockFootballData.premierLeague,
            kickoffDate: .now,
            status: .scheduled,
            score: nil
        )
        _ = try await repository.startAnalysis(for: match)
        let info = try #require(try await repository.allEntries().first?.matchInfo)
        // Team identity (not just names) must survive in the row: results
        // render with real badges and a journal stays re-linkable to its
        // teams even when a provider's spelling of a name changes.
        #expect(info.homeTeamID == 40)
        #expect(info.awayTeamID == 51)
        #expect(info.homeTeamLogo == URL(string: "https://media.example/teams/40.png"))
        #expect(info.awayTeamLogo == nil)
    }

    @Test("refreshSnapshot compares decoded values, not encoded bytes")
    func refreshComparesDecodedValues() async throws {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let repository = LocalJournalRepository(container: container)
        let match = makeMatch()
        _ = try await repository.startAnalysis(for: match)

        let context = container.mainContext
        let record = try #require(
            try context.fetch(FetchDescriptor<JournalRecord>()).first)
        // Re-serialize the stored payload without changing its meaning:
        // pretty-printed JSON, same decoded MatchSnapshotInfo, different
        // bytes. Then mark the row as synced — a refresh that changes
        // nothing must not re-dirty it or rewrite the blob.
        let value = try JSONSerialization.jsonObject(with: record.matchSnapshotData)
        record.matchSnapshotData = try JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        record.syncState = .synced
        try context.save()

        _ = try await repository.refreshSnapshot(for: match)

        #expect(record.syncState == .synced,
                "a value-equal refresh must not mark the row dirty")
        let roundTrip = try JSONSerialization.data(
            withJSONObject: try JSONSerialization.jsonObject(with: record.matchSnapshotData),
            options: [.prettyPrinted, .sortedKeys])
        #expect(record.matchSnapshotData == roundTrip,
                "a value-equal refresh must leave the stored bytes alone")
    }

    @Test("Snapshot rows written before enrichment still decode")
    func legacySnapshotInfoDecodes() throws {
        let legacy = Data(
            #"{"fixtureId":1,"homeTeamName":"A","homeTeamCode":"AAA","awayTeamName":"B","awayTeamCode":"BBB","competitionName":"PL","kickoffDate":"2026-12-20T19:00:00Z"}"#
                .utf8
        )
        let info = try JSONDecoder.tacticLog.decode(MatchSnapshotInfo.self, from: legacy)
        #expect(info.fixtureId == 1)
        #expect(info.statusRaw == nil && info.homeScore == nil && info.venue == nil)
    }
}
