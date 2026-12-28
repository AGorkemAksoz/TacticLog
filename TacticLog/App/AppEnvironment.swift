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
        if let journalRepository {
            self.journalRepository = journalRepository
        } else if sessions.supabase != nil {
            // Cloud credentials present: local-first writes with Supabase
            // synchronization behind the same repository interface.
            let local = LocalJournalRepository(container: modelContainer)
            self.journalRepository = SyncingJournalRepository(
                local: local,
                gateway: SupabaseCloudGateway(client: sessions.supabase!),
                auth: sessions,
                container: modelContainer
            )
        } else {
            self.journalRepository = LocalJournalRepository(container: modelContainer)
        }
    }

    /// Starts auth/foreground/connectivity-triggered background syncing and
    /// runs the first pass. Call once from the root scene.
    func startSyncLoop() {
        // Cast required: these are concrete members, protocol-extension
        // defaults would statically bind to the no-op otherwise.
        (journalRepository as? SyncingJournalRepository)?.startSyncLoop()
    }

    /// Explicit pull+push (pull-to-refresh, debug actions).
    func refreshFromCloud() async {
        await (journalRepository as? SyncingJournalRepository)?.refreshFromCloud()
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
