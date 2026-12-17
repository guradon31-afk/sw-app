import SwiftUI

@main
struct SWAppApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "applewatch")
                    .font(.system(size: 48))
                Text("Apple Watchのアプリから使います")
                    .font(.headline)
            }
            .padding()
        }
    }
}
