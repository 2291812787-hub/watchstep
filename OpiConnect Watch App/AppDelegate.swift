import Foundation
import WatchKit
import UserNotifications

final class AppDelegate: NSObject, WKApplicationDelegate {
    static let refreshTaskId = "opi.refresh"

    func applicationDidFinishLaunching() {
        // Demo mode: no permission prompts and no APNs registration.
        guard !DemoMode.isActive else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        UserDefaults.appGroup.removeObject(forKey: "opi.registered")
        Task { @MainActor in
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            RelayRegistration.shared.start()
        }
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        RelayRegistration.shared.receivedDeviceToken(deviceToken)
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        NSLog("[opi] remote notification registration failed: \(error.localizedDescription)")
    }

    // Background push (remote dismiss). The payload carries sealed {"i": id}.
    func didReceiveRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> WKBackgroundFetchResult {
        guard let c = userInfo["c"] as? String,
              let sealed = OpiCrypto.base64urlDecode(c),
              let data = try? OpiCrypto.open(sealed, using: PairingKeys.shared.encKey),
              let remove = try? JSONDecoder().decode(RemovePayload.self, from: data) else {
            return .noData
        }
        AppModel.shared.markPaired()
        if let bt = remove.bt {
            SharedStore().saveStatus(PhoneStatus(bt: bt, bc: remove.bc ?? false, at: Date()))
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [remove.i])
        AppModel.shared.remove(id: remove.i)
        return .newData
    }

    static func scheduleNextRefresh() {
        let date = Date(timeIntervalSinceNow: 30 * 60)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: date,
                                                         userInfo: Self.refreshTaskId as NSString) { _ in }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        if notification.request.content.userInfo["opi"] != nil { AppModel.shared.markPaired() }
        if notification.request.content.userInfo["q"] as? Bool == true { return [.list] }
        return [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        let actionId = response.actionIdentifier
        let payload = (response.notification.request.content.userInfo["opi"] as? [String: Any])
            .flatMap(NotifPayload.init(jsonObject:))
        if actionId == UNNotificationDismissActionIdentifier {
            AppModel.shared.remove(id: id)
            // 划掉也要告诉手机（它得把状态栏那条一起撤）；走中继 + BLE 双路。
            Task { await ActionDelivery.send(.dismiss(id: id), id: id) }
            return
        }
        if actionId.hasPrefix("act.") {
            guard let idx = Int(actionId.dropFirst(4)),
                  let payload,
                  let action = payload.x?[safe: idx] else { return }
            let text = (response as? UNTextInputNotificationResponse)?.userText
            // Actions are .foreground, so the app is about to become active.
            AppModel.shared.sendState = .sending
            AppModel.shared.insert(payload)
            AppModel.shared.openNotification(id: payload.i)
            // 必须在这个回调里就把消息发出去：等 App 起来再连 BLE 往往已经晚了。
            Task {
                let msg = BLEMessage.action(id: payload.i, idx: idx, label: action.l, text: text)
                let r = await ActionDelivery.send(msg, id: payload.i)
                await MainActor.run {
                    // .sent 才算真送达；.bleOnly 是手机在旁边走蓝牙；
                    // .queued 明确告诉用户「已排队，稍后补发」，不再永远卡在发送中
                    AppModel.shared.sendState = (r == .queued) ? .queued : .sent
                }
            }
            return
        }
        // Default tap: keep the notification and open the detail view.
        if let payload {
            AppModel.shared.insert(payload)
            AppModel.shared.openNotification(id: payload.i)
            await Categories.ensureRegistered(for: payload)
            let delivered = await center.deliveredNotifications()
            if !delivered.contains(where: { $0.request.identifier == payload.i }) {
                let request = UNNotificationRequest(identifier: payload.i,
                                                    content: NotificationContent.make(for: payload, quiet: true),
                                                    trigger: nil)
                try? await center.add(request)
            }
        } else {
            AppModel.shared.openNotification(id: id)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension UserDefaults {
    static var appGroup: UserDefaults {
        UserDefaults(suiteName: PairingKeys.appGroup) ?? .standard
    }
}
