import SwiftUI

/// The three main navigation destinations: Matches, My Journal, Profile.
/// No additional main tabs are allowed by the product spec.
struct AppRootView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var selection: Tab = .matches

    enum Tab: Hashable {
        case matches
        case journal
        case profile
    }

    var body: some View {
        TabView(selection: $selection) {
            MatchesRootView()
                .tabItem {
                    Label("Matches", systemImage: "soccerball")
                }
                .tag(Tab.matches)

            JournalRootView()
                .tabItem {
                    Label("My Journal", systemImage: "book.closed")
                }
                .tag(Tab.journal)

            ProfileRootView()
                .tabItem {
                    Label("Profile", systemImage: "person")
                }
                .tag(Tab.profile)
        }
        .tint(TLColor.primary)
        .task {
            // Cloud-first: restore (or create) the Supabase session at launch.
            // With no credentials configured this is a no-op; with network
            // problems the app stays usable offline and sync retries later.
            await environment.sessionStore.restore()
            environment.startSyncLoop()
        }
    }
}

#Preview {
    AppRootView()
        .environment(AppEnvironment(modelContainer: AppEnvironment.makeModelContainer(inMemory: true)))
}
