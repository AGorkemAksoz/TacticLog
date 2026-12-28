import Testing
import Foundation
import SwiftData
@testable import TacticLog

/// Matches tab filter behaviour: Upcoming / Live / Finished must follow the
/// provider-supplied fixture status, never a guess from the kickoff time.
@MainActor
struct MatchesViewModelFilterTests {
    /// Deterministic provider: always answers with the given fixtures, no
    /// date filtering (the RemoteMatchProviderTests cover query params).
    private struct StubProvider: MatchProviding {
        let fixtures: [FootballMatch]
        var error: (any Error)?

        func matches(competitionID: Int?, from: Date?, to: Date?) async throws -> [FootballMatch] {
            if let error { throw error }
            return fixtures
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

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
        id: Int,
        status: MatchStatus,
        kickoff: Date,
        competitionID: Int = 39,
        home: String = "Home FC"
    ) -> FootballMatch {
        FootballMatch(
            providerFixtureId: id,
            homeTeam: Team(id: id * 10 + 1, name: home, code: "HOM"),
            awayTeam: Team(id: id * 10 + 2, name: "Away FC", code: "AWY"),
            competition: Competition(id: competitionID, name: "Test League", country: "Testland"),
            kickoffDate: kickoff,
            status: status,
            score: nil
        )
    }

    private func makeViewModel(fixtures: [FootballMatch], error: (any Error)? = nil) throws
        -> MatchesViewModel
    {
        MatchesViewModel(
            provider: StubProvider(fixtures: fixtures, error: error),
            journalRepository: try makeRepository()
        )
    }

    /// The whole point: statuses classify by provider data, deliberately
    /// contradicting the kickoff times.
    private var fixtures: [FootballMatch] {
        [
            // Scheduled but kickoff already passed → still Upcoming.
            makeMatch(id: 1, status: .scheduled, kickoff: .now.addingTimeInterval(-7_200)),
            // Live with an old kickoff timestamp (overnight match) → Live.
            makeMatch(id: 2, status: .live(minute: 55, elapsed: 55),
                      kickoff: .now.addingTimeInterval(-86_400)),
            // Finished but kickoff in the future → Finished.
            makeMatch(id: 3, status: .finished, kickoff: .now.addingTimeInterval(7_200)),
            // Postponed → Upcoming (documented filter behaviour).
            makeMatch(id: 4, status: .postponed, kickoff: .now.addingTimeInterval(3_600)),
            // Halftime counts as live.
            makeMatch(id: 5, status: .halftime, kickoff: .now),
        ]
    }

    @Test("Upcoming filter shows scheduled and postponed by provider status, not clock")
    func upcoming() async throws {
        let viewModel = try makeViewModel(fixtures: fixtures)
        await viewModel.load()
        viewModel.statusFilter = .upcoming
        await viewModel.load()
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [1, 4])
    }

    @Test("Live filter shows in-play and halftime fixtures regardless of kickoff time")
    func live() async throws {
        let viewModel = try makeViewModel(fixtures: fixtures)
        await viewModel.load()
        viewModel.statusFilter = .live
        await viewModel.load()
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [2, 5])
        #expect(viewModel.liveCount == 2)
    }

    @Test("Finished filter shows finished fixtures regardless of kickoff time")
    func finished() async throws {
        let viewModel = try makeViewModel(fixtures: fixtures)
        await viewModel.load()
        viewModel.statusFilter = .finished
        await viewModel.load()
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [3])
    }

    @Test("Competition filter chips narrow the visible list")
    func competitionFilter() async throws {
        let mixed = fixtures + [
            makeMatch(id: 6, status: .scheduled, kickoff: .now, competitionID: 203, home: "Other FC"),
        ]
        let viewModel = try makeViewModel(fixtures: mixed)
        await viewModel.load()
        viewModel.statusFilter = .upcoming
        await viewModel.load()
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [1, 4, 6])

        viewModel.competitionFilter = 203
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [6])
    }

    @Test("Provider failure degrades to an error banner, never a crash")
    func providerError() async throws {
        let viewModel = try makeViewModel(fixtures: [], error: MatchProviderError.unavailable)
        await viewModel.load()
        #expect(viewModel.matches.isEmpty)
        #expect(viewModel.errorMessage != nil)
    }

    @Test("Empty match day loads cleanly with no error")
    func emptyDay() async throws {
        let viewModel = try makeViewModel(fixtures: [])
        await viewModel.load()
        #expect(viewModel.matches.isEmpty)
        #expect(viewModel.errorMessage == nil)
    }
}
