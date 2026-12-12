import SwiftUI

@main
struct MeditationApp: App {
    @StateObject private var vm = MeditationVM()
    @State private var booted = false

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(vm)
                .preferredColorScheme(.dark)
                .task {
                    guard !booted else { return }
                    booted = true
                    SilentCenter.shared.install()
                    PhoneReceiver.shared.activate()
                    await vm.boot()
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var vm: MeditationVM

    var body: some View {
        TabView {
            SessionFlowView()
                .tabItem { Label("打坐", systemImage: "figure.mind.and.body") }
            HistoryView()
                .tabItem { Label("记录", systemImage: "list.bullet.rectangle") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .tint(Theme.ink)
    }
}

enum Theme {
    static let bg = Color(red: 0.06, green: 0.07, blue: 0.09)
    static let card = Color(red: 0.11, green: 0.12, blue: 0.15)
    static let ink = Color(red: 0.55, green: 0.85, blue: 0.72)
    static let warn = Color(red: 0.95, green: 0.68, blue: 0.42)
}