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

        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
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
            journalRepository: try makeRepository(),
            defaults: MatchesViewModelDateQueryTests.isolatedDefaults()
        )
    }

    /// The whole point: statuses classify by provider data, deliberately
    /// contradicting the kickoff times. All kickoffs sit on the current
    /// local day (the VM only ever lists fixtures under their own calendar
    /// day); the contradiction is carried by the statuses, not by dates.
    private var fixtures: [FootballMatch] {
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: .now)
        func sameDay(_ hour: Int, minute: Int = 0) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: midnight) ?? midnight
        }
        return [
            // Scheduled with a kickoff that may already have passed → still
            // Upcoming, because the provider says scheduled.
            makeMatch(id: 1, status: .scheduled, kickoff: sameDay(1)),
            // Live with an early-morning kickoff (a long-running evening
            // match, if the test machine is late in the day) → Live.
            makeMatch(id: 2, status: .live(minute: 55, elapsed: 55),
                      kickoff: sameDay(0, minute: 30)),
            // Finished with a late kickoff that may still be ahead →
            // Finished, because the provider says finished.
            makeMatch(id: 3, status: .finished, kickoff: sameDay(23, minute: 30)),
            // Postponed → Upcoming (documented filter behaviour).
            makeMatch(id: 4, status: .postponed, kickoff: sameDay(12)),
            // Halftime counts as live.
            makeMatch(id: 5, status: .halftime, kickoff: sameDay(15, minute: 30)),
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
/// selected local calendar day — one request, that day only, never a
/// range or a neighboring day. Loads are driven explicitly here the way
/// `.task(id: queryIdentity)` drives them in the view.
/// Review fixes: the status segment is a per-day decision, abandoned and
/// cancelled fixtures are results the Finished list must show, and a
/// segment emptied by the filter alone offers a way back to the games.
@MainActor
struct MatchesViewModelStatusSegmentTests {
    /// Answers with different fixtures per queried day, like the real proxy.
    private final class DayProvider: MatchProviding, @unchecked Sendable {
        var dayFixtures: [Date: [FootballMatch]] = [:]
        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
            dayFixtures[day] ?? []
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    private func makeMatch(id: Int, status: MatchStatus, kickoff: Date) -> FootballMatch {
        FootballMatch(
            providerFixtureId: id,
            homeTeam: Team(id: id * 10 + 1, name: "Home \(id)", code: "HOM"),
            awayTeam: Team(id: id * 10 + 2, name: "Away \(id)", code: "AWY"),
            competition: Competition(id: 39, name: "Test League", country: "Testland"),
            kickoffDate: kickoff,
            status: status,
            score: nil
        )
    }

    private func makeViewModel(provider: DayProvider) throws -> MatchesViewModel {
        MatchesViewModel(
            provider: provider,
            journalRepository: try MatchesViewModelDateQueryTests.makeRepository(),
            defaults: MatchesViewModelDateQueryTests.isolatedDefaults()
        )
    }

    @Test("a manual segment pick applies to its day only; a new day re-applies the smart default")
    func segmentChoiceIsScopedToTheDay() async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let provider = DayProvider()
        provider.dayFixtures[today] = [
            makeMatch(id: 1, status: .finished, kickoff: today.addingTimeInterval(3600)),
        ]
        provider.dayFixtures[tomorrow.addingTimeInterval(1)] = [
            makeMatch(id: 2, status: .finished, kickoff: tomorrow.addingTimeInterval(3600)),
        ]
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = today
        await viewModel.load()

        // Fully played day: smart default lands on Finished, user moves to
        // Upcoming for this list only.
        #expect(viewModel.statusFilter == .finished)
        viewModel.setUserStatusFilter(.upcoming)

        // Next day has a live match: the manual Upcoming must not follow
        // the user across days; the smart default takes over again.
        provider.dayFixtures[tomorrow] = [
            makeMatch(id: 3, status: .live(minute: 60, elapsed: nil),
                      kickoff: tomorrow.addingTimeInterval(7200)),
        ]
        viewModel.selectedDate = tomorrow
        await viewModel.load()
        #expect(viewModel.statusFilter == .live,
                "changing day re-applies the smart default instead of keeping yesterday's pick")
    }

    @Test("abandoned and cancelled fixtures belong to the Finished segment")
    func abandonedUnderFinished() async throws {
        let today = Calendar.current.startOfDay(for: .now)
        let provider = DayProvider()
        provider.dayFixtures[today] = [
            makeMatch(id: 1, status: .finished, kickoff: today.addingTimeInterval(3600)),
            makeMatch(id: 2, status: .abandoned, kickoff: today.addingTimeInterval(3600)),
            makeMatch(id: 3, status: .cancelled, kickoff: today.addingTimeInterval(3600)),
        ]
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = today
        await viewModel.load()
        viewModel.setUserStatusFilter(.finished)
        // A called-off match is a final state: hiding it in every segment
        // makes the day look incomplete.
        #expect(Set(viewModel.visibleMatches.map(\.providerFixtureId)) == [1, 2, 3],
                "Finished lists finished, abandoned and cancelled results")
    }

    @Test("a segment emptied by the filter alone points at the segment with games")
    func showMatchesSuggestion() async throws {
        let today = Calendar.current.startOfDay(for: .now)
        let provider = DayProvider()
        provider.dayFixtures[today] = [
            makeMatch(id: 1, status: .finished, kickoff: today.addingTimeInterval(3600)),
            makeMatch(id: 2, status: .finished, kickoff: today.addingTimeInterval(7200)),
        ]
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = today
        await viewModel.load()
        viewModel.setUserStatusFilter(.live)
        #expect(viewModel.visibleMatches.isEmpty)
        // The filtered-empty state needs an action, not just prose: name the
        // segment that actually has fixtures and switch to it on tap.
        #expect(viewModel.segmentWithFixtures == .finished)
        viewModel.showAvailableMatches()
        #expect(viewModel.statusFilter == .finished)
        #expect(viewModel.visibleMatches.count == 2)
    }
}

@MainActor
struct MatchesViewModelDateQueryTests {
    private actor RecordingProvider: MatchProviding {
        private(set) var queriedDays: [Date] = []
        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
            queriedDays.append(day)
            return []
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    @Test("each selected date triggers exactly one request for that date and never a neighbor")
    func selectedDayWindow() async throws {
        let provider = RecordingProvider()
        let viewModel = MatchesViewModel(
            provider: provider,
            journalRepository: try Self.makeRepository(),
            defaults: Self.isolatedDefaults()
        )

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        // Fixed instants (no DST-edge days in December) so expectations are
        // reproducible on any machine timezone.
        let tuesday = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 29, hour: 14))!
        viewModel.selectedDate = tuesday
        await viewModel.load()

        // Exactly one request, for Tuesday's local midnight — no Monday,
        // no Wednesday, no window.
        var days = await provider.queriedDays
        #expect(days.count == 1, "selecting a date fires exactly one provider request")
        #expect(days.first == calendar.startOfDay(for: tuesday),
                "the request names the selected day's local midnight")

        // Tuesday → Wednesday → Thursday: one further request each, each
        // naming only that new day.
        let wednesday = calendar.date(byAdding: .day, value: 1, to: tuesday)!
        viewModel.selectedDate = wednesday
        await viewModel.load()
        let thursday = calendar.date(byAdding: .day, value: 1, to: wednesday)!
        viewModel.selectedDate = thursday
        await viewModel.load()

        days = await provider.queriedDays
        #expect(days.count == 3, "one request per selected date, three selections in all")
        #expect(days[1] == calendar.startOfDay(for: wednesday))
        #expect(days[2] == calendar.startOfDay(for: thursday))
        #expect(Set(days) == Set([
            calendar.startOfDay(for: tuesday),
            calendar.startOfDay(for: wednesday),
            calendar.startOfDay(for: thursday),
        ]), "no neighboring date was ever queried")
    }

    nonisolated static func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "TacticLogTests.\(UUID().uuidString)")!
    }

    static func makeRepository() throws -> LocalJournalRepository {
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

// MARK: - Request lifecycle, race conditions and plan-window states

/// A provider whose answers are gated per day with deterministic delays, so
/// tests can force out-of-order completions and reproduce the recording's
/// "cards ↔ error flicker" scenario without timing luck.
private actor ScriptedProvider: MatchProviding {
    struct Response {
        var delayNanoseconds: UInt64 = 0
        var fixtures: [FootballMatch] = []
        var error: (any Error)?
        /// Mirrors the proxy's degraded (partial) day answers.
        var partial = false
    }

    private(set) var queriedDays: [Date] = []
    private(set) var cancelledDays: [String] = []
    private var responses: [String: Response] = [:]
    private var defaultResponse = Response()

    func setResponse(_ response: Response, forDay day: String) { responses[day] = response }
    func setDefault(_ response: Response) { defaultResponse = response }

    func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
        try await matchesResult(competitionID: competitionID, on: day).matches
    }

    func matchesResult(competitionID: Int?, on day: Date) async throws -> MatchDayResult {
        let dayKey = Self.dayString(day)
        queriedDays.append(day)
        let response = responses[dayKey] ?? defaultResponse
        do {
            try await Task.sleep(nanoseconds: response.delayNanoseconds)
        } catch {
            cancelledDays.append(dayKey)
            throw error
        }
        if let error = response.error { throw error }
        return MatchDayResult(matches: response.fixtures, partial: response.partial)
    }

    func match(fixtureID: Int) async throws -> FootballMatch? { nil }
    func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
    func events(fixtureID: Int) async throws -> [MatchEvent] { [] }

    static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

/// Fixed-window provider: answers inside the interval like a live provider
/// and reports the interval, mirroring the free plan's rolling window.
private actor WindowedProvider: MatchProviding {
    private(set) var queryCount = 0
    let window: DateInterval
    let rejectOutsideWindow: Bool

    init(window: DateInterval, rejectOutsideWindow: Bool = true) {
        self.window = window
        self.rejectOutsideWindow = rejectOutsideWindow
    }

    nonisolated var supportedDateRange: DateInterval? { window }

    func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
        queryCount += 1
        if rejectOutsideWindow, !window.contains(day) {
            throw MatchProviderError.dateOutsideProviderWindow(detail: "try from … to …")
        }
        return []
    }
    func match(fixtureID: Int) async throws -> FootballMatch? { nil }
    func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
    func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
}

@MainActor
struct MatchesViewModelLifecycleTests {
    private static let istanbul = TimeZone(identifier: "Europe/Istanbul")!

    private static func day(_ iso: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = MatchesViewModelLifecycleTests.istanbul
        formatter.calendar = calendar
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: iso)!
    }

    private func makeMatch(id: Int, kickoff: Date) -> FootballMatch {
        FootballMatch(
            providerFixtureId: id,
            homeTeam: Team(id: id * 10 + 1, name: "Home \(id)", code: "HOM"),
            awayTeam: Team(id: id * 10 + 2, name: "Away \(id)", code: "AWY"),
            competition: Competition(id: 39, name: "Premier League", country: "England"),
            kickoffDate: kickoff,
            status: .scheduled,
            score: nil
        )
    }

    private func makeViewModel(
        provider: any MatchProviding,
        defaults: UserDefaults = MatchesViewModelDateQueryTests.isolatedDefaults(),
        now: (@Sendable () -> Date)? = nil
    ) throws -> MatchesViewModel {
        MatchesViewModel(
            provider: provider,
            journalRepository: try MatchesViewModelDateQueryTests.makeRepository(),
            defaults: defaults,
            now: now
        )
    }

    /// The test machine's calendar is what the VM uses for day identity;
    /// pin the scenarios onto the machine's today so identity holds while
    /// the deterministic timestamps keep the fixtures well inside the day.
    private func machineDay(offset: Int = 0) -> Date {
        let calendar = Calendar.current
        let base = calendar.startOfDay(for: .now)
        return calendar.date(byAdding: .day, value: offset, to: base)!
    }

    private func kickoff(on day: Date, hour: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
    }

    // 1. Initial date defaults to today.
    @Test("a fresh selection (nothing persisted) initializes to today")
    func initialDateIsToday() throws {
        let viewModel = try makeViewModel(provider: ScriptedProvider())
        #expect(Calendar.current.isDateInToday(viewModel.selectedDate),
                "no saved day → the navigator opens on the device's current day")
        #expect(viewModel.isViewingToday)
    }

    // 2. Previously selected date restoration.
    @Test("a previously persisted day is restored, clamped onto its own day")
    func persistedDayRestored() throws {
        let defaults = MatchesViewModelDateQueryTests.isolatedDefaults()
        let saved = machineDay(offset: -3).addingTimeInterval(9 * 3600)
        defaults.set(saved.timeIntervalSinceReferenceDate,
                     forKey: MatchesViewModel.selectedDayDefaultsKey)
        let viewModel = try makeViewModel(provider: ScriptedProvider(), defaults: defaults)
        #expect(Calendar.current.isDate(viewModel.selectedDate, inSameDayAs: saved),
                "the restored day is the day the user last navigated to")
        #expect(!viewModel.isViewingToday)
    }

    @Test("navigating days persists the day so a later launch restores it")
    func navigationPersistsDay() throws {
        let defaults = MatchesViewModelDateQueryTests.isolatedDefaults()
        let first = try makeViewModel(provider: ScriptedProvider(), defaults: defaults)
        first.selectedDate = machineDay(offset: 2)
        let second = try makeViewModel(provider: ScriptedProvider(), defaults: defaults)
        #expect(Calendar.current.isDate(second.selectedDate, inSameDayAs: machineDay(offset: 2)))
    }

    // 3 + 4. Tue→Wed and rapid navigation: only the newest day's answer
    // lands on screen, no matter how many selections piled up.
    @Test("rapid navigation across days ends on the newest day's fixtures only")
    func rapidNavigationLandsOnNewestDay() async throws {
        let provider = ScriptedProvider()
        for offset in 1...4 {
            await provider.setResponse(
                ScriptedProvider.Response(
                    delayNanoseconds: UInt64(offset) * 60_000_000, // newer days answer faster
                    fixtures: [makeMatch(id: 100 + offset,
                                         kickoff: kickoff(on: machineDay(offset: offset), hour: 12))]
                ),
                forDay: ScriptedProvider.dayString(machineDay(offset: offset))
            )
        }
        let viewModel = try makeViewModel(provider: provider)
        // Fixtures in this suite are .scheduled; show them under Upcoming.
        viewModel.statusFilter = .upcoming

        // Fire a load per day like rapid tapping of the next-day stepper;
        // each `.task(id:)` restart cancels the previous — mirrored here.
        var running: Task<Void, Never>?
        for offset in 1...4 {
            running?.cancel()
            viewModel.selectedDate = machineDay(offset: offset)
            let task = Task { await viewModel.load() }
            running = task
        }
        await running?.value
        // Let every cancelled predecessor finish (or die) before asserting.
        try await Task.sleep(nanoseconds: 400_000_000)

        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [104],
                "the screen ends showing exactly the newest selected day")
        #expect(viewModel.phase == .loaded)
    }

    // 5. Out-of-order asynchronous responses: the old day answers last.
    @Test("an out-of-order stale response never overwrites the newer result")
    func outOfOrderResponses() async throws {
        let provider = ScriptedProvider()
        let firstDay = machineDay(offset: -1)
        let secondDay = machineDay()
        await provider.setResponse(
            ScriptedProvider.Response(
                delayNanoseconds: 250_000_000,
                fixtures: [makeMatch(id: 700, kickoff: kickoff(on: firstDay, hour: 12))]
            ),
            forDay: ScriptedProvider.dayString(firstDay)
        )
        await provider.setResponse(
            ScriptedProvider.Response(
                delayNanoseconds: 20_000_000,
                fixtures: [makeMatch(id: 800, kickoff: kickoff(on: secondDay, hour: 12))]
            ),
            forDay: ScriptedProvider.dayString(secondDay)
        )
        let viewModel = try makeViewModel(provider: provider)
        viewModel.statusFilter = .upcoming
        viewModel.selectedDate = firstDay

        let stale = Task { await viewModel.load() }
        try await Task.sleep(nanoseconds: 10_000_000) // stale request is in flight
        viewModel.selectedDate = secondDay
        await viewModel.load() // newer load completes first

        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [800])
        try await stale.value // the slow day finally answers…
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [800],
                "the late Tuesday answer must not repaint Wednesday's screen")
    }

    // 6. Stale response cancellation.
    @Test("a superseded load is cancelled instead of finishing into the UI")
    func supersededLoadIsCancelled() async throws {
        let provider = ScriptedProvider()
        let firstDay = machineDay(offset: -1)
        await provider.setResponse(
            ScriptedProvider.Response(delayNanoseconds: 300_000_000),
            forDay: ScriptedProvider.dayString(firstDay)
        )
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = firstDay

        let stale = Task { await viewModel.load() }
        try await Task.sleep(nanoseconds: 10_000_000)
        stale.cancel() // exactly what `.task(id:)` does on the next selection
        await stale.value
        let cancelled = await provider.cancelledDays
        #expect(cancelled.contains(ScriptedProvider.dayString(firstDay)),
                "cancellation reaches the in-flight provider request")
        #expect(viewModel.matches.isEmpty)
    }

    // 7. A failed older date cannot overwrite a newer success.
    @Test("an older request's error cannot replace the newer day's loaded state")
    func oldFailureDoesNotOverwriteNewSuccess() async throws {
        let provider = ScriptedProvider()
        let firstDay = machineDay(offset: -1)
        await provider.setResponse(
            ScriptedProvider.Response(
                delayNanoseconds: 250_000_000,
                error: MatchProviderError.unavailable
            ),
            forDay: ScriptedProvider.dayString(firstDay)
        )
        await provider.setDefault(ScriptedProvider.Response(
            delayNanoseconds: 20_000_000,
            fixtures: [makeMatch(id: 900, kickoff: kickoff(on: machineDay(), hour: 12))]
        ))
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = firstDay

        let stale = Task { await viewModel.load() }
        try await Task.sleep(nanoseconds: 10_000_000)
        viewModel.selectedDate = machineDay()
        await viewModel.load()

        #expect(viewModel.phase == .loaded)
        try await stale.value
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(viewModel.phase == .loaded,
                "the recording's flicker: a late failure may not repaint today as an error")
        #expect(viewModel.errorMessage == nil)
    }

    /// The flicker reproduction: cards for the old day appearing, then an
    /// error, then cards again while the selection never changed.
    @Test("the same selected date never alternates between cards and error")
    func noFlickerForOneDate() async throws {
        let provider = ScriptedProvider()
        await provider.setDefault(ScriptedProvider.Response(
            delayNanoseconds: 5_000_000,
            fixtures: [makeMatch(id: 950, kickoff: kickoff(on: machineDay(), hour: 14))]
        ))
        let viewModel = try makeViewModel(provider: provider)
        viewModel.statusFilter = .upcoming
        // Two triggers racing on the SAME day (stepper re-tap + refresh):
        // the second joins the in-flight load instead of duplicating it.
        async let a: Void = viewModel.load()
        async let b: Void = viewModel.load()
        _ = await (a, b)
        let requests = await provider.queriedDays.count
        #expect(requests == 1, "duplicate triggers for one day make one request")
        #expect(viewModel.phase == .loaded)
        #expect(viewModel.visibleMatches.count == 1)
    }

    // 8. Mock data cannot leak into a remote session.
    @Test("a failing remote provider yields an error state, never mock fixtures")
    func mockDataNeverLeaksIntoRemoteSession() async throws {
        struct AlwaysFailingProvider: MatchProviding {
            func matches(competitionID: Int?, on day: Date) async throws
                -> [FootballMatch] { throw MatchProviderError.unavailable }
            func match(fixtureID: Int) async throws -> FootballMatch? { nil }
            func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
            func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
        }
        let viewModel = try makeViewModel(provider: AlwaysFailingProvider())
        await viewModel.load()
        #expect(viewModel.matches.isEmpty,
                "no sample/mock fixtures stand in for a live session's failure")
        #expect(viewModel.phase == .failed(message: "Could not load matches. Please try again."))
    }

    // 8b. Upstream daily quota: its own state, not "failed", not date-window.
    @Test("a quota_exhausted day shows the daily-limit state, not a generic failure")
    func quotaExhaustedShowsDailyLimit() async throws {
        let provider = ScriptedProvider()
        await provider.setDefault(ScriptedProvider.Response(
            error: MatchProviderError.quotaExhausted))
        let viewModel = try makeViewModel(provider: provider)
        await viewModel.load()
        #expect(viewModel.phase == .dailyLimit)
        #expect(viewModel.matches.isEmpty)
    }

    @Test("a partial day keeps its fixtures and flags the degradation notice")
    func partialDayMarksViewModel() async throws {
        let provider = ScriptedProvider()
        await provider.setDefault(ScriptedProvider.Response(
            fixtures: [makeMatch(id: 960, kickoff: kickoff(on: machineDay(), hour: 12))],
            partial: true
        ))
        let viewModel = try makeViewModel(provider: provider)
        viewModel.statusFilter = .upcoming
        await viewModel.load()
        #expect(viewModel.phase == .loaded)
        #expect(viewModel.isPartialDay,
                "the degraded answer must show the notice, not full coverage")
    }

    @Test("a complete day clears a previous partial marker")
    func partialMarkerResetsBetweenLoads() async throws {
        let provider = ScriptedProvider()
        await provider.setDefault(ScriptedProvider.Response(
            fixtures: [makeMatch(id: 961, kickoff: kickoff(on: machineDay(), hour: 12))],
            partial: true
        ))
        let viewModel = try makeViewModel(provider: provider)
        await viewModel.load()
        #expect(viewModel.isPartialDay)
        await provider.setDefault(ScriptedProvider.Response(
            fixtures: [makeMatch(id: 962, kickoff: kickoff(on: machineDay(), hour: 15))]
        ))
        await viewModel.load()
        #expect(!viewModel.isPartialDay)
    }

    // 9 + 10. Provider-restricted dates: explicit state, zero requests.
    @Test("a date outside the provider plan window shows the restriction state without querying")
    func providerRestrictedDate() async throws {
        let calendar = Calendar.current
        let window = DateInterval(
            start: calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: .now))!,
            end: calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: .now))!
        )
        let provider = WindowedProvider(window: window)
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = calendar.date(byAdding: .day, value: 7,
                                              to: calendar.startOfDay(for: .now))!
        await viewModel.load()

        guard case .dateUnavailable(let message) = viewModel.phase else {
            Issue.record("expected .dateUnavailable, got \(viewModel.phase)")
            return
        }
        #expect(message.contains("rolling window"))
        #expect(await provider.queryCount == 0,
                "a known-rejected date must not burn provider quota")
        #expect(viewModel.matches.isEmpty)
    }

    @Test("a date inside the provider plan window loads normally")
    func insideWindowLoads() async throws {
        let calendar = Calendar.current
        let window = DateInterval(
            start: calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: .now))!,
            end: calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: .now))!
        )
        let provider = WindowedProvider(window: window)
        let viewModel = try makeViewModel(provider: provider)
        await viewModel.load()
        #expect(await provider.queryCount == 1)
        #expect(viewModel.phase == .empty, "windowed but fixture-free day → empty, not error")
    }

    // 11. Empty days keep the empty state (covered above and in the filter
    // suite) — additionally the phase must be .empty, explicitly distinct
    // from a failure.
    @Test("empty day reports the empty phase, not an error")
    func emptyDayPhase() async throws {
        let viewModel = try makeViewModel(provider: ScriptedProvider())
        await viewModel.load()
        #expect(viewModel.phase == .empty)
        #expect(viewModel.errorMessage == nil)
    }

    // 12. A fixture from another calendar day can never be displayed under
    // the selected day, even when the provider misbehaves.
    @Test("fixtures outside the selected local day are dropped before display")
    func foreignDayFixturesAreDropped() async throws {
        let provider = ScriptedProvider()
        let today = machineDay(offset: 0)
        let tomorrow = machineDay(offset: 1)
        await provider.setDefault(ScriptedProvider.Response(fixtures: [
            makeMatch(id: 1, kickoff: kickoff(on: today, hour: 20)),
            makeMatch(id: 2, kickoff: kickoff(on: tomorrow, hour: 1)),  // provider leak
            makeMatch(id: 3, kickoff: kickoff(on: today, hour: 22)),
        ]))
        let viewModel = try makeViewModel(provider: provider)
        viewModel.statusFilter = .upcoming
        await viewModel.load()
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [1, 3],
                "only fixtures whose kickoff is inside the selected local day survive")
    }

    // 13. Retry operates only on the selected date.
    @Test("retry queries the currently selected day and nothing else")
    func retryOnlySelectedDay() async throws {
        let provider = ScriptedProvider()
        let failedDay = machineDay(offset: 2)
        await provider.setResponse(
            ScriptedProvider.Response(error: MatchProviderError.unavailable),
            forDay: ScriptedProvider.dayString(failedDay)
        )
        let viewModel = try makeViewModel(provider: provider)
        viewModel.selectedDate = failedDay
        await viewModel.load()
        #expect(viewModel.phase == .failed(message: "Could not load matches. Please try again."))

        await viewModel.load() // the Retry button's action
        let days = await provider.queriedDays
        #expect(days.count == 2)
        #expect(Set(days) == [Calendar.current.startOfDay(for: failedDay)],
                "every request — including retries — names only the selected day")
    }
}

// MARK: - M3-B: default filter, empty vs filtered-empty, journal badges

@MainActor
struct MatchesViewModelBStatesTests {
    private actor StubProvider: MatchProviding {
        var fixtures: [FootballMatch] = []
        private(set) var queryCount = 0
        func setFixtures(_ fixtures: [FootballMatch]) { self.fixtures = fixtures }
        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
            queryCount += 1
            return fixtures
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    private func makeMatch(
        id: Int,
        status: MatchStatus,
        home: String = "Home FC",
        competitionID: Int = 39
    ) -> FootballMatch {
        FootballMatch(
            providerFixtureId: id,
            homeTeam: Team(id: id * 10 + 1, name: home, code: "HOM"),
            awayTeam: Team(id: id * 10 + 2, name: "Away FC", code: "AWY"),
            competition: Competition(id: competitionID, name: "Test League", country: "Testland"),
            kickoffDate: .now,
            status: status
        )
    }

    private func makeViewModel(provider: any MatchProviding) throws -> MatchesViewModel {
        MatchesViewModel(
            provider: provider,
            journalRepository: try MatchesViewModelDateQueryTests.makeRepository(),
            defaults: MatchesViewModelDateQueryTests.isolatedDefaults()
        )
    }

    @Test("an untouched filter opens on Live when the day has live matches")
    func smartDefaultPrefersLive() async throws {
        let provider = StubProvider()
        await provider.setFixtures([
            makeMatch(id: 1, status: .scheduled),
            makeMatch(id: 2, status: .live(minute: 30, elapsed: 30)),
        ])
        let viewModel = try makeViewModel(provider: provider)
        await viewModel.load()
        #expect(viewModel.statusFilter == .live)
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [2])
    }

    @Test("an untouched filter opens on Upcoming when nothing is live")
    func smartDefaultFallsBackToUpcoming() async throws {
        let provider = StubProvider()
        await provider.setFixtures([
            makeMatch(id: 1, status: .scheduled),
            makeMatch(id: 3, status: .finished),
        ])
        let viewModel = try makeViewModel(provider: provider)
        await viewModel.load()
        #expect(viewModel.statusFilter == .upcoming)

        // A fully played day lands on Finished rather than an empty Upcoming.
        await provider.setFixtures([makeMatch(id: 3, status: .finished)])
        let finishedOnly = try makeViewModel(provider: provider)
        await finishedOnly.load()
        #expect(finishedOnly.statusFilter == .finished)
    }

    @Test("a filter the user picked is never overridden by the smart default")
    func manualFilterWins() async throws {
        let provider = StubProvider()
        await provider.setFixtures([makeMatch(id: 2, status: .live(minute: 30, elapsed: 30))])
        let viewModel = try makeViewModel(provider: provider)
        viewModel.setUserStatusFilter(.upcoming)
        await viewModel.load()
        #expect(viewModel.statusFilter == .upcoming)
        #expect(viewModel.visibleMatches.isEmpty)
    }

    @Test("a truly empty day is distinct from a day emptied by filters")
    func emptyVersusFilteredEmpty() async throws {
        // No fixtures at all → .empty, nothing filterable.
        let emptyProvider = StubProvider()
        let emptyDay = try makeViewModel(provider: emptyProvider)
        await emptyDay.load()
        #expect(emptyDay.phase == .empty)
        #expect(!emptyDay.isFilteringActive)

        // Fixtures exist but the search hides them all → .loaded + filtered-empty.
        let provider = StubProvider()
        await provider.setFixtures([makeMatch(id: 1, status: .scheduled, home: "Arsenal")])
        let viewModel = try makeViewModel(provider: provider)
        viewModel.setUserStatusFilter(.upcoming)
        viewModel.searchText = "Galatasaray"
        await viewModel.load()
        #expect(viewModel.phase == .loaded, "the day has data; only the filters hide it")
        #expect(viewModel.visibleMatches.isEmpty)
        #expect(viewModel.isFilteringActive)

        viewModel.clearFilters()
        #expect(viewModel.searchText.isEmpty)
        #expect(viewModel.competitionFilter == nil)
    }

    @Test("search matches team and competition names case-insensitively")
    func teamSearch() async throws {
        let provider = StubProvider()
        await provider.setFixtures([
            makeMatch(id: 1, status: .scheduled, home: "Arsenal"),
            makeMatch(id: 2, status: .scheduled, home: "Galatasaray", competitionID: 203),
        ])
        let viewModel = try makeViewModel(provider: provider)
        viewModel.setUserStatusFilter(.upcoming)
        await viewModel.load()
        viewModel.searchText = "arsenal"
        #expect(viewModel.visibleMatches.map(\.providerFixtureId) == [1])
        viewModel.searchText = "super" // not in these names; competition is "Test League"
        #expect(viewModel.visibleMatches.isEmpty)
        viewModel.searchText = "test league"
        #expect(viewModel.visibleMatches.count == 2)
    }

    @Test("journal badges refresh when returning to the list without reloading the day")
    func badgeRefreshWithoutRefetch() async throws {
        let provider = StubProvider()
        await provider.setFixtures([makeMatch(id: 42, status: .scheduled)])
        let repository = try MatchesViewModelDateQueryTests.makeRepository()
        let viewModel = MatchesViewModel(
            provider: provider,
            journalRepository: repository,
            defaults: MatchesViewModelDateQueryTests.isolatedDefaults()
        )
        await viewModel.load()
        let match = try #require(viewModel.matches.first)
        #expect(viewModel.analysisState(for: match) == .none)

        // The user starts an analysis on the detail screen, then pops back:
        // the list must show the badge again without a second provider call.
        _ = try await repository.startAnalysis(for: match)
        let requestsBefore = await provider.queryCount
        await viewModel.refreshJournals()
        #expect(viewModel.analysisState(for: match) == .inProgress)
        #expect(await provider.queryCount == requestsBefore,
                "badge refresh is repository-only — it never re-queries the provider")
    }
}
