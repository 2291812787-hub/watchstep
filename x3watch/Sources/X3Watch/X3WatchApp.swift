import SwiftUI
import WatchKit

@main
struct X3WatchApp: App {
    @WKApplicationDelegateAdaptor(X3AppDelegate.self) var delegate
    @StateObject private var store = X3Store.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}

/// 只在"冷启 / 回到前台"时补一次数据。
/// 计时本身由 Text(_, style: .timer) 自己一秒一秒走，不需要轮询、不耗电。
final class X3AppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        Task { @MainActor in await X3Store.shared.refresh() }
    }

    func applicationDidBecomeActive() {
        Task { @MainActor in await X3Store.shared.refresh() }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            task.setTaskCompletedWithSnapshot(false)
        }
    }
}
