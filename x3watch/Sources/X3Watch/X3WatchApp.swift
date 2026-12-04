import SwiftUI

@main
struct X3WatchApp: App {
    @StateObject private var store = X3Store.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}
