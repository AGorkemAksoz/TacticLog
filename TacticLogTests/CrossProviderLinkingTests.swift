import Foundation
import SwiftData
import Testing
@testable import TacticLog

/// A journal is keyed by (provider, fixture id), and the two providers use
/// different id spaces. When the same real match later arrives from the
/// other provider the exact key misses; the second lookup may link only
/// when ALL of these hold: same competition id, same kickoff instant, and
/// both team names equal after trimming, case-folding and collapsing
/// spaces. Provider team ids are never compared across providers.
@Suite("Cross-provider journal linking")
struct CrossProviderLinkingTests {

    @MainActor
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

    /// Fixed kickoffs; exact instants, compared as such.
    private var kickoff: Date {
        var components = DateComponents()
        components.year = 2027; components.month = 1; components.day = 2
        components.hour = 20; components.minute = 0
        return Calendar.current.date(from: components)!
    }

    private func match(
        id: Int,
        provider: MatchDataProviderID,
        kickoff: Date,
        league: Int = 39,
        home: String = "Chelsea",
        away: String = "Brighton",
        teamIdBase: Int = 1000
    ) -> FootballMatch {
        FootballMatch(
            providerFixtureId: id,
            provider: provider,
            homeTeam: Team(id: teamIdBase + 1, name: home, code: "CHE"),
            awayTeam: Team(id: teamIdBase + 2, name: away, code: "BHA"),
            competition: Competition(
                id: league,
                name: league == 203 ? "Super Lig" : "Premier League",
                country: "England"),
            kickoffDate: kickoff,
            status: .scheduled,
            score: nil,
            venue: nil
        )
    }

    private struct StubProvider: MatchProviding {
        let fixtures: [FootballMatch]
        func matches(competitionID: Int?, on day: Date) async throws -> [FootballMatch] {
            fixtures
        }
        func match(fixtureID: Int) async throws -> FootballMatch? { nil }
        func lineups(fixtureID: Int) async throws -> MatchLineups? { nil }
        func events(fixtureID: Int) async throws -> [MatchEvent] { [] }
    }

    // MARK: - Link in both directions

    @Test("An API-Football journal is found when the same match opens from Highlightly")
    @MainActor
    func afJournalOpenedAsHighlightly() async throws {
        let repo = try makeRepository()
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff)
        let hl = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff, teamIdBase: 900_000)

        let started = try await repo.startAnalysis(for: af)

        // Second lookup finds the journal and links the newly seen reference.
        let found = try await repo.journal(matching: hl)
        #expect(found?.id == started.id)
        let hlRef = FixtureRef(provider: .highlightly, fixtureId: 1_325_060_567)
        #expect(found?.linkedRefs.contains(hlRef) == true)

        // Rule 4: the next open is an exact (provider, fixture) hit.
        let exact = try await repo.journal(
            forFixtureId: 1_325_060_567, provider: .highlightly)
        #expect(exact?.id == started.id)

        // Rule 5: Start Analysis on the other side opens it, never duplicates.
        let again = try await repo.startAnalysis(for: hl)
        #expect(again.id == started.id)
        let entries = try await repo.allEntries()
        #expect(entries.count == 1)
    }

    @Test("A Highlightly journal is found when the same match opens from API-Football")
    @MainActor
    func highlightlyJournalOpenedAsAPIFootball() async throws {
        let repo = try makeRepository()
        let hl = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff, teamIdBase: 900_000)
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff)

        let started = try await repo.startAnalysis(for: hl)
        let found = try await repo.journal(matching: af)
        #expect(found?.id == started.id)
        let again = try await repo.startAnalysis(for: af)
        #expect(again.id == started.id)
        let entries = try await repo.allEntries()
        #expect(entries.count == 1)
    }

    // MARK: - Non-matching identities never link

    @Test("A different kickoff instant does not link")
    @MainActor
    func differentKickoffDoesNotLink() async throws {
        let repo = try makeRepository()
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff)
        _ = try await repo.startAnalysis(for: af)

        let oneHourLater = match(
            id: 1_325_060_567, provider: .highlightly,
            kickoff: kickoff.addingTimeInterval(3600), teamIdBase: 900_000)
        let found = try await repo.journal(matching: oneHourLater)
        #expect(found == nil)
    }

    @Test("A different competition id does not link")
    @MainActor
    func differentCompetitionDoesNotLink() async throws {
        let repo = try makeRepository()
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff, league: 39)
        _ = try await repo.startAnalysis(for: af)

        let otherCup = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff,
            league: 2, teamIdBase: 900_000)
        let found = try await repo.journal(matching: otherCup)
        #expect(found == nil)
    }

    @Test("Names are compared after trimming, case-folding and space collapsing")
    @MainActor
    func namesNormalizeBeforeLinking() async throws {
        let repo = try makeRepository()
        let af = match(
            id: 1557546, provider: .apiFootball, kickoff: kickoff,
            home: "Manchester United", away: "Leeds")
        let started = try await repo.startAnalysis(for: af)

        let messy = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff,
            home: "  MANCHESTER    united ", away: "leeds ", teamIdBase: 900_000)
        let found = try await repo.journal(matching: messy)
        #expect(found?.id == started.id)
    }

    // MARK: - Ambiguity (rule 3) and pre-existing duplicates (rule 7)

    @Test("When two journals match the same real match, nothing links and nothing is created")
    @MainActor
    func ambiguousJournalsAreLeftUntouchedAndReported() async throws {
        // Seed the pre-existing duplicate pair directly: rows as they were
        // written before linking existed (one real match, two journals).
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let repo = LocalJournalRepository(container: container)
        let userId = await repo.currentUserId
        let context = container.mainContext
        let seeded: [MatchJournal]
        for id in [1557546, 1557547] {
            let info = MatchSnapshotInfo(
                match: match(id: id, provider: .apiFootball, kickoff: kickoff))
            let record = JournalRecord(
                id: UUID(),
                userId: userId,
                fixtureId: id,
                providerRaw: MatchDataProviderID.apiFootball.rawValue,
                analysisStatusRaw: AnalysisStatus.inProgress.rawValue,
                currentPhaseRaw: AnalysisPhase.preMatch.rawValue,
                createdAt: .now,
                updatedAt: .now,
                matchSnapshotData: try JSONEncoder.tacticLog.encode(info)
            )
            context.insert(record)
        }
        try context.save()
        let entries = try await repo.allEntries()
        seeded = entries.map(\.journal)

        let hl = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff, teamIdBase: 900_000)

        // Lookup: ambiguous → no link.
        let found = try await repo.journal(matching: hl)
        #expect(found == nil)

        // Start Analysis: reports instead of creating a third row.
        await #expect(throws: JournalRepositoryError.duplicateJournalsForMatch) {
            try await repo.startAnalysis(for: hl)
        }

        // Both journals stay exactly as they were.
        let after = try await repo.allEntries()
        #expect(after.count == 2)
        let firstAgain = try await repo.journal(forFixtureId: 1557546, provider: .apiFootball)
        let secondAgain = try await repo.journal(forFixtureId: 1557547, provider: .apiFootball)
        #expect(seeded.count == 2)
        #expect(firstAgain?.updatedAt == seeded.first { $0.fixtureId == 1557546 }?.updatedAt)
        #expect(secondAgain?.updatedAt == seeded.first { $0.fixtureId == 1557547 }?.updatedAt)
        #expect(firstAgain?.linkedRefs.isEmpty == true)
        #expect(secondAgain?.linkedRefs.isEmpty == true)
    }

    // MARK: - Verified cross-provider name pairs

    /// The real 2026-12-30 PL fixture, verbatim names from the saved
    /// payloads: API-Football fixture 1557545 says "Newcastle",
    /// Highlightly fixture 1325471579 says "Newcastle United"; both say
    /// "Nottingham Forest", league 39, kickoff 2026-12-30T19:30Z.
    @Test("The payload-verified Newcastle / Newcastle United pair links")
    @MainActor
    func verifiedNewcastlePairLinks() async throws {
        let repo = try makeRepository()
        let kickoff = Calendar.current.date(
            from: { var c = DateComponents()
                c.year = 2026; c.month = 12; c.day = 30; c.hour = 22; c.minute = 30; return c }()
        )!
        let af = match(
            id: 1_557_545, provider: .apiFootball, kickoff: kickoff,
            home: "Newcastle", away: "Nottingham Forest")
        let started = try await repo.startAnalysis(for: af)

        let hl = match(
            id: 1_325_471_579, provider: .highlightly, kickoff: kickoff,
            home: "Newcastle United", away: "Nottingham Forest", teamIdBase: 29_000)
        let found = try await repo.journal(matching: hl)
        #expect(found?.id == started.id)
    }

    @Test("Names that differ but are not a verified pair never link")
    @MainActor
    func unverifiedNamePairDoesNotLink() async throws {
        let repo = try makeRepository()
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff,
                       home: "Manchester United", away: "Chelsea")
        _ = try await repo.startAnalysis(for: af)

        // "Man United" is the same club in speech, but no saved payload
        // pairs it with "Manchester United": linking must not guess.
        let other = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff,
            home: "Man United", away: "Chelsea", teamIdBase: 900_000)
        let found = try await repo.journal(matching: other)
        #expect(found == nil)
    }

    // MARK: - Pre-competition-id snapshots (rule 4)

    @Test("A journal stored without a competition id links on competition name")
    @MainActor
    func legacySnapshotWithoutCompetitionIdLinks() async throws {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let repo = LocalJournalRepository(container: container)
        let context = container.mainContext

        // A snapshot in the pre-M3 shape: no competitionID stored.
        let af = match(id: 1_557_545, provider: .apiFootball, kickoff: kickoff)
        var info = MatchSnapshotInfo(match: af)
        info.competitionID = nil
        let record = JournalRecord(
            id: UUID(),
            userId: await repo.currentUserId,
            fixtureId: af.providerFixtureId,
            providerRaw: af.provider.rawValue,
            analysisStatusRaw: AnalysisStatus.inProgress.rawValue,
            currentPhaseRaw: AnalysisPhase.preMatch.rawValue,
            createdAt: .now,
            updatedAt: .now,
            matchSnapshotData: try JSONEncoder.tacticLog.encode(info)
        )
        context.insert(record)
        try context.save()

        let hl = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff, teamIdBase: 900_000)
        let found = try await repo.journal(matching: hl)
        #expect(found?.id == record.id)
    }

    @Test("A journal stored without a competition id does not link across competition names")
    @MainActor
    func legacySnapshotWithDifferentCompetitionNameDoesNotLink() async throws {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let repo = LocalJournalRepository(container: container)
        let context = container.mainContext

        var info = MatchSnapshotInfo(
            match: match(id: 4500001, provider: .apiFootball, kickoff: kickoff,
                         league: 203, home: "Galatasaray", away: "Fenerbahçe"))
        info.competitionID = nil
        let record = JournalRecord(
            id: UUID(),
            userId: await repo.currentUserId,
            fixtureId: 4500001,
            providerRaw: MatchDataProviderID.apiFootball.rawValue,
            analysisStatusRaw: AnalysisStatus.inProgress.rawValue,
            currentPhaseRaw: AnalysisPhase.preMatch.rawValue,
            createdAt: .now,
            updatedAt: .now,
            matchSnapshotData: try JSONEncoder.tacticLog.encode(info)
        )
        context.insert(record)
        try context.save()

        // Same teams/kickoff shape as the Premier League test match: the
        // stored competition name ("Super Lig") is the only discriminator.
        let otherCompetition = match(
            id: 1_325_060_999, provider: .highlightly, kickoff: kickoff,
            home: "Galatasaray", away: "Fenerbahçe", teamIdBase: 900_000)
        let found = try await repo.journal(matching: otherCompetition)
        #expect(found == nil)
    }

    // MARK: - Listing (rule 6)

    @Test("Match list badges show the linked analysis after the provider switch")
    @MainActor
    func listBadgeShowsLinkedAnalysis() async throws {
        let repo = try makeRepository()
        let af = match(id: 1557546, provider: .apiFootball, kickoff: kickoff)
        _ = try await repo.startAnalysis(for: af)

        // The same real match now arrives from Highlightly with a new id.
        let hl = match(
            id: 1_325_060_567, provider: .highlightly, kickoff: kickoff, teamIdBase: 900_000)
        let viewModel = MatchesViewModel(
            provider: StubProvider(fixtures: [hl]),
            journalRepository: repo,
            defaults: MatchesViewModelDateQueryTests.isolatedDefaults()
        )
        await viewModel.load()
        #expect(viewModel.journal(for: hl) != nil)
        #expect(viewModel.analysisState(for: hl) == .inProgress)
    }
}
