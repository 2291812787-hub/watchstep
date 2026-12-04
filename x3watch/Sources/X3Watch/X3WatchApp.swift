import SwiftUI
import WatchKit

@main
struct X3WatchApp: App {
    @WKApplicationDelegateAdaptor(X3AppDelegate.self) var delegate
    @StateObject private var store = X3Store.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
        // 手表上「切回 App」不会重建视图，只会让场景重新变成 active。
        // 这才是回到前台时可靠的刷新点；原来的 applicationDidBecomeActive
        // 是 iOS 的方法，watchOS 的 WKApplicationDelegate 里根本没有，从没被调用过。
        .onChange(of: phase) { _, p in
            if p == .active {
                Task { @MainActor in
                    await store.refresh()
                    store.startPolling()
                }
            } else if p != .active {
                store.stopPolling()
            }
        }
    }
}

/// 冷启时补一次数据。之后的刷新交给 ContentView 的轮询和场景切换。
final class X3AppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        Task { @MainActor in await X3Store.shared.refresh() }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            task.setTaskCompletedWithSnapshot(false)
        }
    }
}
