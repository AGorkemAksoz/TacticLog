import Foundation
import SwiftData

/// Composition root. One instance is created at launch and injected into
/// the SwiftUI environment; features depend on the protocols, never on
/// concrete services. Swapping mock providers for live Edge-Function
/// clients (Milestone 2) happens here only.
@MainActor
@Observable
final class AppEnvironment {
    let matchProvider: any MatchProviding
    let journalRepository: any JournalRepository
    let modelContainer: ModelContainer
    let sessionStore: SessionStore

    init(
        matchProvider: (any MatchProviding)? = nil,
        modelContainer: ModelContainer,
        journalRepository: any JournalRepository? = nil,
        sessionStore: SessionStore? = nil
    ) {
        let sessions = sessionStore ?? SessionStore(config: SupabaseConfig.fromBundle)
        self.sessionStore = sessions
        if let matchProvider {
            self.matchProvider = matchProvider
        } else if let client = sessions.supabase {
            // Credentials present: live provider through the football Edge
            // Function; the session store guarantees an (anonymous) session.
            let store = sessions
            self.matchProvider = RemoteMatchProvider(
                transport: SupabaseFootballProxyTransport(client: client),
                ensureSession: { await store.ensureAnonymousSession() }
            )
        } else {
            // No Supabase credentials in the build: fully offline on mocks.
            self.matchProvider = MockMatchProvider()
        }
        self.modelContainer = modelContainer
        let repository: any JournalRepository
        if let journalRepository {
            repository = journalRepository
        } else if sessions.supabase != nil {
            // Cloud credentials present: local-first writes with Supabase
            // synchronization behind the same repository interface.
            let local = LocalJournalRepository(container: modelContainer)
            repository = SyncingJournalRepository(
                local: local,
                gateway: SupabaseCloudGateway(client: sessions.supabase!),
                auth: sessions,
                container: modelContainer
            )
        } else {
            repository = LocalJournalRepository(container: modelContainer)
        }
        self.journalRepository = repository
        // Whatever engine got selected, its lifecycle is exposed explicitly;
        // local-only repositories yield nil and nothing pretends to sync.
        self.syncLifecycle = repository as? any SyncLifecycle
    }

    /// The cloud sync engine when one is configured (`nil` in local-only
    /// builds). Explicit lifecycle surface — no protocol-extension no-ops,
    /// so a configured engine can never silently fail to start.
    let syncLifecycle: (any SyncLifecycle)?

    /// Starts auth/foreground/connectivity-triggered background syncing and
    /// runs the first pass. Call once from the root scene. With no engine
    /// configured this is an explicit local-only build — never a silent
    /// protocol-extension default hiding a missing implementation.
    func startSyncLoop() {
        syncLifecycle?.startSyncLoop()
    }

    /// Explicit pull+push (pull-to-refresh, debug actions).
    func refreshFromCloud() async {
        await syncLifecycle?.refreshFromCloud()
    }

    /// Persistent store with an in-memory fallback so previews and test
    /// launches never crash on store migration problems.
    static func makeModelContainer(inMemory: Bool = false) -> ModelContainer {
        let schema = Schema([
            JournalRecord.self, NoteRecord.self, SnapshotRecord.self,
            HalfTimeReviewRecord.self, PostMatchReviewRecord.self,
            SyncCursorRecord.self,
        ])
        let configuration = ModelConfiguration(
            "tacticlog",
            schema: schema,
            isStoredInMemoryOnly: inMemory
        )
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            return try! ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
        }
    }
}
