import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "sportscourt")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
            Text("TacticLog")
                .font(.largeTitle.bold())
            Text("iOS 17+")
                .foregroundStyle(.secondary)
        }
        .padding()
    }
}

#Preview {
    ContentView()
}
