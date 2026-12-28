import SwiftUI

@main
struct TacticLogApp: App {
    @State private var environment: AppEnvironment

    init() {
        let container = AppEnvironment.makeModelContainer()
        _environment = State(initialValue: AppEnvironment(modelContainer: container))
    }

    var body: some Scene {
        WindowGroup {
            AppRootView()
                .environment(environment)
                .tint(TLColor.primary)
                .preferredColorScheme(.dark)
                .background(TLColor.background)
        }
    }
}
