import SwiftUI
import WatchKit

@main
struct OpiConnectApp: App {
    @WKApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { model.open(url: $0) }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                PhoneLink.shared.start(state: "active")
                // 之前没发出去的回复，回到前台时补发（超过 10 分钟的直接丢）
                Task { await ActionDelivery.flushQueue() }
                // The NSE/AppDelegate may have set the flag while we were suspended.
                if UserDefaults.appGroup.bool(forKey: "opi.paired") { model.markPaired() }
                RelayRegistration.shared.resume()
                model.reload()
            case .background:
                PhoneLink.shared.goBackground()
                AppDelegate.scheduleNextRefresh()
            default:
                break
            }
        }
        .backgroundTask(.appRefresh(AppDelegate.refreshTaskId)) {
            // Reconnect when paired: flush queued messages and pick up fresh
            // battery/calendar/media state (welcome + inbound burst, ~3 s quiet).
            if model.paired {
                // 后台刷新也是补发窗口：手表联网机会少，这里能捞回不少
                await ActionDelivery.flushQueue()
                await PhoneLink.shared.start(state: "background")
                let deadline = Date().addingTimeInterval(20)
                // Wait for the welcome + inbound burst (status/media/cal), then ~3 s of
                // silence with an empty outbound queue, capped at 20 s total.
                while Date() < deadline {
                    if await PhoneLink.shared.status == .authenticated,
                       await PhoneLink.shared.inboundIdle(3),
                       PendingQueue.shared.count == 0 { break }
                    try? await Task.sleep(for: .seconds(0.5))
                }
                await PhoneLink.shared.disconnect()
            }
            await AppDelegate.scheduleNextRefresh()
        }
    }
}
