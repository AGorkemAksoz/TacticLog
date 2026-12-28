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

    private func makeMatch() -> FootballMatch {
        FootballMatch(
            providerFixtureId: 900_001,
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
}
