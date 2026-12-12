import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 打坐期间一个通知都不发

/// iOS 不允许 App 直接开关免打扰，但能在打坐期间「自己闭嘴」：
/// 撤掉本 App 所有已排程通知，并登记打坐区间，区间内收到的一切本地通知直接丢弃。
/// 打坐期间唯一会响的，是用户自己的闹钟和别的 App —— 那些靠 Focus 模式压。
final class SilentCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SilentCenter()
    private let key = "med.silentRange"
    private var cached: (Date, Date)?

    private override init() { super.init() }

    func install() {
        if cached == nil { load() }
        UNUserNotificationCenter.current().delegate = self
    }

    private func load() {
        let d = UserDefaults.standard
        if let a = d.object(forKey: key + ".a") as? Date, let b = d.object(forKey: key + ".b") as? Date {
            cached = (a, b)
        }
    }

    func begin() {
        cached = (Date(), Date().addingTimeInterval(6 * 3600))
        save()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func end() {
        cached = nil
        save()
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(cached?.0, forKey: key + ".a")
        d.set(cached?.1, forKey: key + ".b")
    }

    var isSilenced: Bool {
        if cached == nil { load() }
        guard let c = cached else { return false }
        return Date() >= c.0 && Date() <= c.1
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(isSilenced ? [] : [.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}