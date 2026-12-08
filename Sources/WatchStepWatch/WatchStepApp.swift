import SwiftUI
import WatchKit
import UserNotifications

@main
struct WatchStepApp: App {
    @WKApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var engine = WatchEngine.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .onAppear { engine.boot() }
        }
    }
}

/// App 在前台（用户正抬腕看着界面）时，系统默认不显示横幅。
/// 这样"只有一下震动、抬腕什么都没有"就发生了 —— 所以必须接管一次。
final class NudgePresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NudgePresenter()

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // 前台呈现的通知**不会进通知中心**（系统既定行为），因此
        // getDeliveredNotifications 永远看不到它 —— 引擎的"认账"必然落空，
        // 它以为这一轮没催过，几十秒后又补一条，用户就看到两条数字不一样的提醒。
        // 在呈现的当下补记一笔，把这条漏洞从根上堵掉。
        WatchEngine.shared.notePresented(notification.request.identifier)
        // App 就在前台：**不响**、不弹横幅。
        // watchOS 前台给 .alert 并不会真的显示任何界面（只有 iOS 才有横幅），
        // 结果就是「没弹窗、光听见滴滴滴滴」。这里只让它静音落进通知中心，
        // 屏幕上由 App 自己的提醒列表展示。
        completionHandler([.list])
    }

    /// 用户点了通知上那个「进入主界面」按钮，或者在表上双指互点。
    ///
    /// Series 9 及以上，双指互点执行的就是「这条通知的主要操作」——
    /// 我们只挂一个 `.foreground` 的 action，所以互点必然选中它，
    /// 不用碰屏幕就能直接进主界面。只挂一个也是为了让互点没有歧义。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == NotificationPlanner.openActionID {
            // 系统已经把我们拉起来了，这里顺手把引擎叫醒 ——
            // 否则一进来显示的是上一轮的旧步数，又要等一轮。
            WatchEngine.shared.boot()
            WatchEngine.shared.tick(force: true)
        }
        completionHandler()
    }
}

/// 后台唤醒都从这里进 —— 这是"app 被系统叫醒"的唯一统一入口。
final class AppDelegate: NSObject, WKApplicationDelegate {

    func applicationDidFinishLaunching() {
        NetLog.mark("LAUNCH")          // 每次冷启先留一条：证明 App 真的起来了
        NetLog.snapshot()
        NudgePresenter.shared.install()
        WatchEngine.shared.boot()

        // 注册远程通知，拿 APNs token。
        //
        // 为什么非要这个：本地预排的通知正文在排进去那一刻就冻死了，
        // 表睡着的时候没有任何机会改它 —— 于是「已经走满 150 步」了还照样弹
        // 「还差 140 步」。只有服务器推过来的通知，才能在弹出前被
        // NotificationService 扩展抓去、现查一次步数、把正文改成真的。
        WKExtension.shared().registerForRemoteNotifications()

        // 自报家门：这一行到了服务器，就说明表上的 App 真的起来了、且走得通网。
        DiagUpload.ping("LAUNCH", extra: ["token": NudgePush.shared.token() ?? "none"])
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        NetLog.mark("APNS " + hex.prefix(8))
        WatchEngine.shared.setPushToken(hex)
        // 完整 token 也报上去：服务器拿到它就能立刻发一条真的试试，
        // 不用等下一轮催命。
        DiagUpload.ping("APNS_OK", extra: ["token": hex])
        UNUserNotificationCenter.current().getNotificationSettings { s in
            DiagUpload.ping("NOTIF_AUTH", extra: [
                "status": "\(s.authorizationStatus.rawValue)",
                "alert": "\(s.alertSetting.rawValue)",
                "sound": "\(s.soundSetting.rawValue)",
                "badge": "\(s.badgeSetting.rawValue)"
            ])
        }
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        NetLog.mark("APNS FAIL " + error.localizedDescription)
        DiagUpload.ping("APNS_FAIL", extra: [
            "err": error.localizedDescription,
            "domain": (error as NSError).domain,
            "code": (error as NSError).code,
        ])
    }

    func applicationDidBecomeActive() {
        // 无条件对账：从挂起回来时，内存和现实可能已经不一致
        // 用户抬腕点进来的这一刻，就是「今天该上传了」的信号 —— 直接强制读一次，
        // 不受 30 分钟节流限制。读的是最近 3 晚的睡眠分段，很便宜。
        HealthSleep.shared.tick(force: true) { s in
            DispatchQueue.main.async { WatchEngine.shared.setHealthSleepStatus(s) }
        }
        WatchEngine.shared.tick(force: true)
    }

    func applicationWillResignActive() {
        // 离开前把通知排好，这是挂起期间唯一能震手腕的东西
        WatchEngine.shared.tick(force: true)
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            WatchEngine.shared.tick(force: true)
            WatchBackgroundScheduler.shared.reschedule()
            switch task {
            case let t as WKApplicationRefreshBackgroundTask:
                t.setTaskCompletedWithSnapshot(false)
            case let t as WKSnapshotRefreshBackgroundTask:
                t.setTaskCompleted(restoredDefaultState: false, estimatedSnapshotExpiration: .distantFuture, userInfo: nil)
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }
}

