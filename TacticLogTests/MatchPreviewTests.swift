import Testing
import Foundation
import SwiftData
@testable import TacticLog

/// M3-C: Match Details screen behaviour — lineup availability vs failure,
/// live refresh bookkeeping, CTA failure handling, note row attribution.
@MainActor
struct MatchPreviewViewModelTests {
    private struct LineupProvider: MatchProviding {
        var fixture: FootballMatch
        var lineupsResult: Result<MatchLineups?, any Error> = .success(nil)

        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] { [fixture] }
        func match(fixtureID: Int) async throws -> FootballMatch? { fixture }
        func lineups(fixtureID: Int) async throws -> MatchLineups? {
            try lineupsResult.get()
        }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    /// A repository whose journal store works but whose startAnalysis always
    /// fails — the exact condition the CTA must surface instead of silently
    /// navigating into a room with no journal.
    private struct StartFailingRepository: JournalRepository {
        var currentUserId: UUID { UUID() }
        func journal(forFixtureId fixtureId: Int) async throws -> MatchJournal? { nil }
        @discardableResult
        func startAnalysis(for match: FootballMatch) async throws -> MatchJournal {
            throw JournalRepositoryError.encodingFailed
        }
        @discardableResult
        func refreshSnapshot(for match: FootballMatch) async throws -> MatchJournal {
            throw JournalRepositoryError.encodingFailed
        }
        func addNote(_ note: MatchNote) async throws {}
        func addSnapshot(_ snapshot: TacticalSnapshot) async throws {}
        func updatePhase(_ phase: AnalysisPhase, for journalId: UUID) async throws {}
        func markCompleted(journalId: UUID) async throws {}
        func reopen(journalId: UUID) async throws {}
        func deleteJournal(id: UUID) async throws {}
        func deleteNote(id: UUID) async throws {}
        func deleteSnapshot(id: UUID) async throws {}
        func restoreJournal(id: UUID) async throws {}
        func restoreNote(id: UUID) async throws {}
        func restoreSnapshot(id: UUID) async throws {}
        func allEntries() async throws -> [JournalEntry] { [] }
        func notes(journalId: UUID) async throws -> [MatchNote] { [] }
        func snapshots(journalId: UUID) async throws -> [TacticLog.TacticalSnapshot] { [] }
        func snapshot(id: UUID) async throws -> TacticLog.TacticalSnapshot? { nil }
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func makeMatch(status: MatchStatus = .scheduled, score: MatchScore? = nil) -> FootballMatch {
        FootballMatch(
            providerFixtureId: 1557546,
            homeTeam: Team(id: 40, name: "Tottenham", code: "TOT"),
            awayTeam: Team(id: 51, name: "Brighton", code: "BHA"),
            competition: Competition(id: 39, name: "Premier League", country: "England"),
            kickoffDate: .now.addingTimeInterval(-3600),
            status: status,
            score: score
        )
    }

    @Test("lineups that fail to load are distinguishable from lineups not announced")
    func lineupFailureVersusAbsence() async throws {
        // Not announced: the provider answers successfully with nil.
        let quiet = MatchPreviewViewModel(
            match: makeMatch(),
            provider: LineupProvider(fixture: makeMatch()),
            journalRepository: LocalJournalRepository(container: try makeContainer())
        )
        await quiet.load()
        #expect(quiet.lineups == nil)
        #expect(!quiet.lineupsLoadFailed, "an announced-less fixture is not a failure")

        // Load failed: the UI must offer Retry, not claim "not announced".
        let broken = MatchPreviewViewModel(
            match: makeMatch(),
            provider: LineupProvider(
                fixture: makeMatch(),
                lineupsResult: .failure(MatchProviderError.unavailable)
            ),
            journalRepository: LocalJournalRepository(container: try makeContainer())
        )
        await broken.load()
        #expect(broken.lineups == nil)
        #expect(broken.lineupsLoadFailed)
    }

    @Test("load refreshes the match state, stamps last-updated, and updates the stored snapshot")
    func liveRefreshUpdatesStateAndSnapshot() async throws {
        let container = try makeContainer()
        let repository = LocalJournalRepository(container: container)
        let viewModel = MatchPreviewViewModel(
            match: makeMatch(status: .live(minute: 20, elapsed: 20), score: MatchScore(home: 0, away: 0)),
            provider: LineupProvider(
                fixture: makeMatch(status: .finished, score: MatchScore(home: 2, away: 1))
            ),
            journalRepository: repository
        )
        _ = try await repository.startAnalysis(for: viewModel.match)

        await viewModel.load()
        #expect(viewModel.match.status.isFinished, "the detail screen shows the newest provider state")
        #expect(viewModel.match.score == MatchScore(home: 2, away: 1))
        #expect(viewModel.lastUpdated != nil, "the UI needs an honest last-updated marker")

        let entry = try #require(try await repository.allEntries().first)
        #expect(entry.matchInfo.statusRaw == "finished")
        #expect(entry.matchInfo.homeScore == 2 && entry.matchInfo.awayScore == 1,
                "My Journal can show the final result later without a provider call")
    }

    @Test("preview chips badge abandoned and cancelled like the match cards")
    func previewChipsMatchCardBadges() throws {
        // MatchCardView badges Abandoned/Cancelled; the preview header had
        // its own copy of the mapping and silently fell through to
        // "Upcoming • HH:mm Kickoff" for both.
        func chip(_ status: MatchStatus) -> MatchPreviewChip {
            MatchPreviewChip.of(makeMatch(status: status))
        }
        #expect(chip(.abandoned) == .pill(.abandoned))
        #expect(chip(.cancelled) == .pill(.cancelled))
        #expect(chip(.postponed) == .pill(.postponed))
        #expect(chip(.finished) == .pill(.finished))
        // Halftime counts as live and carries a display minute, so both
        // the card and the preview badge it with the minute, not a pill.
        if case .live = chip(.halftime) {} else {
            Issue.record("halftime keeps the minute badge, as on the card")
        }
        if case .live = chip(.live(minute: 63, elapsed: 66)) {} else {
            Issue.record("a live fixture keeps the minute badge")
        }
        guard case .pill(.upcoming) = chip(.scheduled) else {
            Issue.record("a scheduled fixture keeps the kickoff pill")
            return
        }
    }

    @Test("a failed provider refresh says so and does not stamp Updated")
    func failedRefreshIsSurfacedNotStamped() async throws {
        // The fixture fetch fails while everything else answers fine: the
        // screen keeps the stale match state, so "Updated HH:mm" would be
        // a lie and silence would read as "there is nothing new".
        final class FlakyProvider: MatchProviding, @unchecked Sendable {
            var matchFails = true
            func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] { [] }
            func match(fixtureID: Int) async throws -> FootballMatch? {
                if matchFails { throw MatchProviderError.unavailable }
                return FootballMatch(
                    providerFixtureId: 1557546,
                    homeTeam: Team(id: 40, name: "Tottenham", code: "TOT"),
                    awayTeam: Team(id: 51, name: "Brighton", code: "BHA"),
                    competition: Competition(id: 39, name: "Premier League", country: "England"),
                    kickoffDate: .now.addingTimeInterval(-3600),
                    status: .live(minute: 60, elapsed: 60),
                    score: MatchScore(home: 1, away: 0)
                )
            }
            func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
            func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
        }
        let provider = FlakyProvider()
        let viewModel = MatchPreviewViewModel(
            match: makeMatch(status: .live(minute: 30, elapsed: 30)),
            provider: provider,
            journalRepository: LocalJournalRepository(container: try makeContainer())
        )
        await viewModel.load()
        #expect(viewModel.matchLoadFailed, "the view must be able to show a refresh error")
        #expect(viewModel.lastUpdated == nil, "no fresh match data means no Updated HH:mm stamp")

        // Recovery: a later load that succeeds clears the notice and stamps.
        provider.matchFails = false
        await viewModel.load()
        #expect(!viewModel.matchLoadFailed)
        #expect(viewModel.lastUpdated != nil)
    }

    @Test("starting twice yields exactly one journal")
    func startAnalysisIsIdempotent() async throws {
        let repository = LocalJournalRepository(container: try makeContainer())
        let viewModel = MatchPreviewViewModel(
            match: makeMatch(),
            provider: LineupProvider(fixture: makeMatch()),
            journalRepository: repository
        )
        let first = await viewModel.startAnalysis()
        let second = await viewModel.startAnalysis()
        #expect(first?.id == second?.id)
        #expect(try await repository.allEntries().count == 1)
    }

    @Test("a failed start reports an error and does not pretend a journal exists")
    func startAnalysisFailureIsVisible() async throws {
        let viewModel = MatchPreviewViewModel(
            match: makeMatch(),
            provider: LineupProvider(fixture: makeMatch()),
            journalRepository: StartFailingRepository()
        )
        let created = await viewModel.startAnalysis()
        #expect(created == nil)
        #expect(viewModel.journal == nil)
        #expect(viewModel.startAnalysisError != nil,
                "the CTA must surface the failure instead of opening an empty room")
    }

    @Test("live matches poll on the five-minute cadence the proxy cache already caps")
    func livePollingCadence() {
        let viewModel = MatchPreviewViewModel(
            match: makeMatch(status: .live(minute: 60, elapsed: 60)),
            provider: LineupProvider(fixture: makeMatch()),
            journalRepository: StartFailingRepository()
        )
        #expect(viewModel.shouldPollForUpdates)
        #expect(MatchPreviewViewModel.livePollInterval == 300,
                "one refresh per five minutes matches the server-side live TTL")

        let finished = MatchPreviewViewModel(
            match: makeMatch(status: .finished),
            provider: LineupProvider(fixture: makeMatch()),
            journalRepository: StartFailingRepository()
        )
        #expect(!finished.shouldPollForUpdates)
    }

    @Test("note rows attribute the observed team, minute and category")
    func noteRowLabels() {
        let match = makeMatch()
        let journal = MatchJournal(userId: UUID(), fixtureId: match.providerFixtureId)
        func note(team: ObservedTeam, minute: Int?, added: Int? = nil) -> MatchNote {
            MatchNote(journalId: journal.id, minute: minute, addedTime: added,
                      category: .pressing, teamRef: team, content: "n")
        }
        #expect(MatchPreviewView.noteLeadText(note(team: .home, minute: 58), in: match)
                == "Tottenham • 58' • Pressing")
        #expect(MatchPreviewView.noteLeadText(note(team: .away, minute: 12), in: match)
                == "Brighton • 12' • Pressing")
        #expect(MatchPreviewView.noteLeadText(note(team: .both, minute: 90, added: 3), in: match)
                == "Both teams • 90+3' • Pressing",
                "stoppage renders as 90+3, never summed into 93")
        #expect(MatchPreviewView.noteLeadText(note(team: .home, minute: nil), in: match)
                == "Tottenham • Pressing", "a note without a minute omits the clock segment")
    }
}
