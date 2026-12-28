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
        matchProvider: any MatchProviding = MockMatchProvider(),
        modelContainer: ModelContainer,
        journalRepository: any JournalRepository? = nil,
        sessionStore: SessionStore? = nil
    ) {
        self.matchProvider = matchProvider
        self.modelContainer = modelContainer
        self.journalRepository = journalRepository ?? LocalJournalRepository(container: modelContainer)
        self.sessionStore = sessionStore ?? SessionStore(config: SupabaseConfig.fromBundle)
    }

    /// Persistent store with an in-memory fallback so previews and test
    /// launches never crash on store migration problems.
    static func makeModelContainer(inMemory: Bool = false) -> ModelContainer {
        let schema = Schema([JournalRecord.self, NoteRecord.self, SnapshotRecord.self])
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
