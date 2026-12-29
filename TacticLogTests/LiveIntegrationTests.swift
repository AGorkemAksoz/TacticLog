import Foundation
import SwiftData
import Testing
@testable import TacticLog

/// M2 Step 5 live integration: exercises the real Supabase project, the
/// deployed football Edge Function and the real API-Football provider.
///
/// Opt-in only: skipped unless `TACTICLOG_LIVE_URL` and `TACTICLOG_LIVE_KEY`
/// environment variables are present, so the offline suite never touches the
/// network. Run with:
///   xcodebuild test … -env TACTICLOG_LIVE_URL <url> -env TACTICLOG_LIVE_KEY <publishable key>
///
/// Live API-Football plan limits (free plan) that these tests respect:
/// season archive access 2022-2024, `date` queries only inside the current
/// +/-1 day window, and `last`/`next` parameters are not available.
enum LiveEnv {
    static let config: SupabaseConfig? = {
        let env = ProcessInfo.processInfo.environment
        var url = env["TACTICLOG_LIVE_URL"]
        var key = env["TACTICLOG_LIVE_KEY"]
        if url == nil || key == nil,
           let data = FileManager.default.contents(atPath: "/tmp/tacticlog_live_env.json"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            url = url ?? json["url"]
            key = key ?? json["key"]
        }
        guard let url, !url.isEmpty, let key, !key.isEmpty,
              let base = URL(string: url)
        else { return nil }
        return SupabaseConfig(url: base, publishableKey: key)
    }()
    static var enabled: Bool { config != nil }

    /// Shared anonymous identities (the free-tier auth rate limiter allows a
    /// handful of sign-ups per hour, so the suite reuses two identities
    /// instead of signing up per test). Backs off on 429s before giving up.
    @MainActor
    final class Identities {
        static let shared = Identities()
        private var created: [SessionStore] = []
        private var nextStorageKey = 0

        func session(numbered index: Int) async -> SessionStore? {
            while created.count <= index {
                guard let store = await signUp() else { return nil }
                created.append(store)
            }
            return created[index]
        }

        private func signUp() async -> SessionStore? {
            // Distinct auth storage keys keep concurrent identities from
            // overwriting each other's session: supabase-swift shares auth
            // state between clients built with the same key (see
            // SessionStore.init authStorageKey).
            let storageKey = "tacticlog-live-\(nextStorageKey)"
            nextStorageKey += 1
            for wait in [0, 15, 45] {
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                }
                let store = SessionStore(
                    config: LiveEnv.config, authStorageKey: storageKey)
                await store.ensureAnonymousSession()
                if store.syncUserID != nil { return store }
            }
            return nil
        }
    }

    /// Today's date in the provider's date-parameter format.
    static func providerDate(offsetDays: Int = 0) -> String {
        let day = Calendar(identifier: .gregorian).date(
            byAdding: .day, value: offsetDays, to: .now) ?? .now
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: day)
    }
}

// MARK: - Shared helpers

/// Fetches a shared live identity; when the hosted auth service throttles
/// sign-ups the caller skips with a warning instead of failing: a plan
/// limit must never be reported as an implementation failure.
@MainActor
private func liveSession(numbered index: Int = 0) async -> SessionStore? {
    guard let store = await LiveEnv.Identities.shared.session(numbered: index) else {
        Issue.record(
            "skipped: anonymous sign-up unavailable (hosted auth rate limit)",
            severity: .warning
        )
        return nil
    }
    return store
}

// MARK: - Phase C: auth + provider through the deployed Edge Function

@Suite("Live: Edge Function + API-Football", .enabled(if: LiveEnv.enabled))
@MainActor
struct LiveProviderTests {

    @Test("anonymous session is created and yields an authenticated identity")
    func anonymousSession() async throws {
        guard let store = await liveSession() else { return }
        #expect(store.supabase != nil)
        #expect(store.syncUserID != nil, "anonymous sign-in must yield a user id")
    }

    @Test("proxy status capabilities report the Highlightly fallback window")
    func liveCapabilities() async throws {
        guard let store = await liveSession() else { return }
        let provider = RemoteMatchProvider(
            transport: SupabaseFootballProxyTransport(client: try #require(store.supabase)),
            ensureSession: { await store.ensureAnonymousSession() }
        )
        let capabilities = try #require(
            await provider.capabilities(), "status operation must decode")
        #expect(capabilities.highlightlyConfigured,
                "HIGHLIGHTLY_API_KEY is configured on the deployed function")
        let range = try #require(capabilities.supportedDateRange)
        // A day one week out is outside the AF free-plan window but inside
        // the HL fallback window — exactly what widens the Matches gate.
        let oneWeekOut = Date().addingTimeInterval(7 * 86_400)
        #expect(range.contains(oneWeekOut))
    }

    @Test("real fixtures through the proxy map into app models")
    func liveFixtures() async throws {        guard let store = await liveSession() else { return }
        let transport = SupabaseFootballProxyTransport(
            client: try #require(store.supabase))
        let provider = RemoteMatchProvider(
            transport: transport,
            ensureSession: { await store.ensureAnonymousSession() }
        )
        // Free plan: `date` is accepted only inside the current +/-1 day
        // window and without a league/season filter.
        let response = try await transport.fetch(
            operation: "fixtures", params: ["date": LiveEnv.providerDate()])
        let fixtures = APIFootballMapper.mapFixtures(response.data, provider: response.provider)
        #expect(!fixtures.isEmpty, "provider returned a page without fixtures")

        // Detail + lineups + events for a real fixture through the provider.
        let fixture = try #require(fixtures.first)
        let detail = try await provider.match(fixtureID: fixture.providerFixtureId)
        #expect(detail?.providerFixtureId == fixture.providerFixtureId)
        // Graceful on missing provider data: nil or a mapped value, never a
        // crash or a throw for fixtures the provider simply has no lineups of.
        _ = try await provider.lineups(fixtureID: fixture.providerFixtureId)
        _ = try await provider.events(fixtureID: fixture.providerFixtureId)
    }

    @Test("archived season fixtures, lineups and events map (free-plan window)")
    func archivedSeasonFixtureChain() async throws {
        guard let store = await liveSession() else { return }
        let transport = SupabaseFootballProxyTransport(
            client: try #require(store.supabase))
        let provider = RemoteMatchProvider(
            transport: transport,
            ensureSession: { await store.ensureAnonymousSession() }
        )
        // league + historical season is the documented free-plan path.
        let response = try await transport.fetch(operation: "fixtures", params: [
            "league": "203", "season": "2024",
        ])
        let fixtures = APIFootballMapper.mapFixtures(response.data, provider: response.provider)
        let finished = fixtures.first { match in
            if case .finished = match.status { return true }
            return false
        }
        let fixture = try #require(finished ?? fixtures.first)

        let detail = try await provider.match(fixtureID: fixture.providerFixtureId)
        #expect(detail != nil)
        let lineups = try await provider.lineups(fixtureID: fixture.providerFixtureId)
        if let lineups {
            #expect(!lineups.home.players.isEmpty || !lineups.away.players.isEmpty,
                    "mapped lineups must carry players when the provider has them")
        }
        let events = try await provider.events(fixtureID: fixture.providerFixtureId)
        #expect(!events.isEmpty, "a finished Süper Lig match has events upstream")
        #expect(events.contains { $0.type == .goal || $0.type == .cardYellow || $0.type == .cardRed },
                "goal/card events must map through")
    }

    @Test("league-filtered list works via date discovery on the free plan")
    func leagueFilterThroughDateDiscovery() async throws {
        guard let store = await liveSession() else { return }
        let transport = SupabaseFootballProxyTransport(
            client: try #require(store.supabase))
        let provider = RemoteMatchProvider(
            transport: transport,
            ensureSession: { await store.ensureAnonymousSession() }
        )
        // date-based discovery + client-side competition filter: the free
        // plan answers the date query, so a league filter must not require
        // the restricted league+season endpoint any more. Any surviving
        // plan limit surfaces as a typed MatchProviderError, never a crash.
        do {
            let matches = try await provider.matches(
                competitionID: 203, on: .now)
            #expect(matches.allSatisfy { $0.competition.id == 203 },
                    "client-side filter keeps only the requested competition")
        } catch let error as MatchProviderError {
            switch error {
            case .rateLimited:
                Issue.record(
                    "skipped: provider rate limited (\(error))",
                    severity: .warning
                )
            case .unavailable, .dateOutsideProviderWindow, .quotaExhausted:
                break // tolerated: provider outage/plan rejection surfaces typed
            }
        }
    }
    @Test("provider.matches date discovery answers real fixtures on the free plan")
    func dateBasedMatches() async throws {
        guard let store = await liveSession() else { return }
        let transport = SupabaseFootballProxyTransport(
            client: try #require(store.supabase))
        let provider = RemoteMatchProvider(
            transport: transport,
            ensureSession: { await store.ensureAnonymousSession() }
        )
        do {
            let matches = try await provider.matches(competitionID: nil, on: .now)
            let enabled = Set(CompetitionConfig.enabled.map(\.providerLeagueID))
            #expect(matches.allSatisfy { enabled.contains($0.competition.id) },
                    "only the app's competitions surface from the mixed-league day")
            if matches.isEmpty {
                Issue.record("no enabled-competition fixtures today (legitimately empty day)",
                             severity: .warning)
            }
        } catch let error as MatchProviderError {
            switch error {
            case .rateLimited:
                Issue.record("skipped: provider rate limited", severity: .warning)
            case .unavailable, .dateOutsideProviderWindow, .quotaExhausted:
                break // typed degradation, rendered by the UI banner
            }
        }
    }
}

// MARK: - Phase D: cloud sync lifecycle against the real database

@Suite("Live: cloud sync smoke", .enabled(if: LiveEnv.enabled))
@MainActor
struct LiveSyncSmokeTests {
    /// A journal for a synthetic future fixture id, unique per test run so
    /// test rows never collide with anything else in the dev project.
    private func makeMatch() -> FootballMatch {
        FootballMatch(
            providerFixtureId: Int.random(in: 7_000_000..<9_000_000),
            homeTeam: Team(id: 900_001, name: "Test Home FC", code: "THF"),
            awayTeam: Team(id: 900_002, name: "Test Away FC", code: "TAF"),
            competition: Competition(
                id: 203, name: "Sync Test League", country: "Testland"),
            kickoffDate: .now.addingTimeInterval(86_400),
            status: .scheduled,
            score: nil
        )
    }

    private struct Stack {
        let container: ModelContainer
        let repo: SyncingJournalRepository
    }

    /// Fresh device: in-memory store bound to an authenticated session.
    private func makeStack(session: SessionStore) throws -> Stack {
        let container = AppEnvironment.makeModelContainer(inMemory: true)
        let local = LocalJournalRepository(container: container)
        let repo = SyncingJournalRepository(
            local: local,
            gateway: SupabaseCloudGateway(client: try #require(session.supabase)),
            auth: session,
            container: container,
            mutationDebounce: .seconds(300) // every pass stays explicit
        )
        return Stack(container: container, repo: repo)
    }

    @Test("journal, note and snapshot push to cloud and restore on a fresh device")
    func createSyncRestore() async throws {
        guard let session = await liveSession() else { return }
        #expect(session.syncUserID != nil)
        let a = try makeStack(session: session)
        await a.repo.runSyncPass()

        let journal = try await a.repo.startAnalysis(for: makeMatch())
        let note = MatchNote(
            journalId: journal.id, minute: 12, category: .pressing,
            additionalTags: [], teamRef: .home, playerRef: nil,
            content: "Live smoke note v1"
        )
        try await a.repo.addNote(note)
        let snapshot = TacticalSnapshot(
            journalId: journal.id, teamSide: .away, minute: 31,
            phase: .inPossession,
            payload: SnapshotPayload(formationLabel: "4-3-3", players: [], annotations: []),
            note: "Live smoke snapshot"
        )
        try await a.repo.addSnapshot(snapshot)
        try await a.repo.updatePhase(.secondHalf, for: journal.id)

        await a.repo.runSyncPass()

        // Fresh device, same identity: everything must come back from cloud.
        let b = try makeStack(session: session)
        await b.repo.runSyncPass()

        let entries = try await b.repo.allEntries()
        #expect(entries.contains { $0.journal.id == journal.id },
                "journal must restore from cloud on a fresh device")
        let notes = try await b.repo.notes(journalId: journal.id)
        #expect(notes.map(\.content) == ["Live smoke note v1"])
        let snaps = try await b.repo.snapshots(journalId: journal.id)
        #expect(snaps.map(\.note) == ["Live smoke snapshot"])
        #expect(entries.first { $0.journal.id == journal.id }?.journal.currentPhase == .secondHalf,
                "the updated phase must ride along")

        // Cleanup: tombstone the test records and confirm they leave the
        // other device too (also covers the tombstone pull path live).
        try await a.repo.deleteNote(id: note.id)
        try await a.repo.deleteSnapshot(id: snapshot.id)
        try await a.repo.deleteJournal(id: journal.id)
        await a.repo.runSyncPass()
        await b.repo.runSyncPass()
        let afterDelete = try await b.repo.allEntries()
        #expect(!afterDelete.contains { $0.journal.id == journal.id },
                "the journal tombstone must propagate to the other device")
    }

    @Test("offline write converges once the sync pass runs after reconnect")
    func offlineWriteConverges() async throws {
        guard let session = await liveSession() else { return }
        let a = try makeStack(session: session)
        await a.repo.runSyncPass()

        // Device B (same identity) writes while no sync pass ever runs —
        // the offline state: the mutation stays queued locally.
        let b = try makeStack(session: session)
        let journal = try await b.repo.startAnalysis(for: makeMatch())
        await b.repo.runSyncPass() // reconnect + push

        let c = try makeStack(session: session)
        await c.repo.runSyncPass()
        let entries = try await c.repo.allEntries()
        #expect(entries.contains { $0.journal.id == journal.id },
                "the queued offline write must land after reconnect")

        // Cleanup.
        try await c.repo.deleteJournal(id: journal.id)
        await c.repo.runSyncPass()
    }

    @Test("restore clears the tombstone across devices")
    func tombstoneThenRestore() async throws {
        guard let session = await liveSession() else { return }
        let a = try makeStack(session: session)
        await a.repo.runSyncPass()
        let journal = try await a.repo.startAnalysis(for: makeMatch())
        await a.repo.runSyncPass()

        try await a.repo.deleteJournal(id: journal.id)
        await a.repo.runSyncPass()

        let b = try makeStack(session: session)
        await b.repo.runSyncPass()
        let midEntries = try await b.repo.allEntries()
        #expect(!midEntries.contains { $0.journal.id == journal.id })

        // Explicit restore is the only path that clears a tombstone.
        try await a.repo.restoreJournal(id: journal.id)
        await a.repo.runSyncPass()
        await b.repo.runSyncPass()
        let restored = try await b.repo.allEntries()
        #expect(restored.contains { $0.journal.id == journal.id },
                "the restore must propagate")

        // Cleanup.
        try await a.repo.deleteJournal(id: journal.id)
        await a.repo.runSyncPass()
    }

    @Test("two anonymous users see only their own rows")
    func crossUserIsolation() async throws {
        guard let userASession = await liveSession(numbered: 0) else { return }
        let userA = try makeStack(session: userASession)
        await userA.repo.runSyncPass()
        let journalA = try await userA.repo.startAnalysis(for: makeMatch())
        await userA.repo.runSyncPass()

        // Second, unrelated anonymous identity. The hosted auth service
        // allows only a couple of sign-ups per hour; when the second
        // identity is unavailable the isolation check is skipped with a
        // warning rather than failing the run (RLS itself is also covered
        // by the Postgres-level test suite).
        guard let userBSession = await LiveEnv.Identities.shared.session(numbered: 1)
        else {
            Issue.record(
                "skipped: second anonymous identity unavailable (auth sign-up rate limit)",
                severity: .warning
            )
            try await userA.repo.deleteJournal(id: journalA.id)
            await userA.repo.runSyncPass()
            return
        }
        #expect(userBSession.syncUserID != userASession.syncUserID)
        let userB = try makeStack(session: userBSession)
        await userB.repo.runSyncPass()
        let bEntries = try await userB.repo.allEntries()
        #expect(!bEntries.contains { $0.journal.id == journalA.id },
                "RLS/sync must not leak another user\'s journal")

        let journalB = try await userB.repo.startAnalysis(for: makeMatch())
        await userB.repo.runSyncPass()
        await userA.repo.runSyncPass()
        let aEntries = try await userA.repo.allEntries()
        #expect(!aEntries.contains { $0.journal.id == journalB.id },
                "isolation must hold in both directions")

        // Cleanup: each user deletes only its own record.
        try await userA.repo.deleteJournal(id: journalA.id)
        try await userB.repo.deleteJournal(id: journalB.id)
        await userA.repo.runSyncPass()
        await userB.repo.runSyncPass()
    }
}
