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

/// Selected-day wiring: the day stepper in MatchesRootView changes
/// `selectedDate`, and every load must ask the provider for exactly the
/// selected local calendar day — the adjacent-day bug lived in what the
/// VM sends here combined with what the provider filters.
@MainActor
struct MatchesViewModelDateQueryTests {
    private actor RecordingProvider: MatchProviding {
        private(set) var queries: [(from: Date?, to: Date?)] = []
        func matches(competitionID: Int?, from: Date?, to: Date?) async throws
            -> [FootballMatch]
        {
            queries.append((from, to))
            return []
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    @Test("loading queries exactly the selected local day and follows the stepper")
    func selectedDayWindow() async throws {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let provider = RecordingProvider()
        let viewModel = MatchesViewModel(
            provider: provider, journalRepository: LocalJournalRepository(container: container))

        func lastQuery(after previousCount: Int) async throws -> (from: Date?, to: Date?) {
            for _ in 0..<200 {
                let queries = await provider.queries
                if queries.count > previousCount { return queries[queries.count - 1] }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            Issue.record("provider was never queried again")
            return (nil, nil)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        // Fixed instants (no DST-edge days in December) so expectations are
        // reproducible on any machine timezone.
        viewModel.selectedDate = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 29, hour: 14))!
        let tuesday = try await lastQuery(after: 0)
        #expect(tuesday.from == calendar.startOfDay(for: viewModel.selectedDate),
                "the query opens at the selected day's local midnight")
        let withinOneDay = try #require(tuesday.to).timeIntervalSince(tuesday.from!) < 86_400
        #expect(withinOneDay, "the query window never crosses into the next local day")

        // Day stepper: next day must re-query with the next day's window.
        viewModel.selectedDate = calendar.date(byAdding: .day, value: 1, to: viewModel.selectedDate)!
        let wednesday = try await lastQuery(after: 1)
        let dayGap = calendar.dateComponents(
            [.day], from: tuesday.from!, to: wednesday.from!).day
        #expect(dayGap == 1, "the stepper shifts the queried window by exactly one local day")
    }
}

/// Match Card kickoff label: always the absolute kickoff instant rendered
/// in a timezone — never a string assembled from the screen's selected day.
struct MatchCardKickoffLabelTests {
    private func instant(_ iso: String) throws -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return try #require(f.date(from: iso))
    }

    @Test("kickoff renders in the given timezone's wall clock")
    func localRendering() throws {
        let istanbul = TimeZone(identifier: "Europe/Istanbul")!
        let utc = TimeZone(identifier: "UTC")!
        // 2026-12-29T19:30:00Z — a real Dec 29 Premier League kickoff.
        let kickoff = try instant("2026-12-29T19:30:00Z")
        #expect(MatchCardView.kickoffLabel(kickoff, timeZone: utc) == "19:30")
        #expect(MatchCardView.kickoffLabel(kickoff, timeZone: istanbul) == "22:30",
                "UTC+3 kickoff shown on the same calendar day in Istanbul")
        // A fixture whose UTC date and local date differ: Dec 29 23:59Z is
        // 02:59 Dec 30 in Istanbul — the label follows the instant, not any
        // header date.
        let late = try instant("2026-12-29T23:59:00Z")
        #expect(MatchCardView.kickoffLabel(late, timeZone: istanbul) == "02:59")
    }
}
