import Foundation
import UserNotifications
import WidgetKit

struct NotifItem: Identifiable, Equatable {
    var id: String { payload.i }
    let payload: NotifPayload
    var date: Date { Date(timeIntervalSince1970: TimeInterval(payload.w) / 1000) }
}

enum SendState {
    case idle, sending, sent, queued
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var items: [NotifItem] = []
    @Published var paired = UserDefaults.appGroup.bool(forKey: "opi.paired")
    @Published var relayRegistered = false
    @Published var sendState: SendState = .idle
    @Published var phoneStatus: PhoneStatus?
    @Published var path: [Route] = []

    // 保留：BLE 链路仍会带来这些数据，界面已不再展示（日历/音乐/查找手机已移除）
    @Published var media: MediaSnapshot?
    @Published var ringing = false
    @Published var calendar: CalendarCache?

    let store = SharedStore()

    // Typed navigation path for HomeView (deep links + notification detail).
    enum Route: Hashable {
        case detail(id: String)
        case settings
    }

    private init() {
        phoneStatus = store.status()
    }

    // Deep links: wanxin://home
    func open(url: URL) {
        guard url.scheme == "wanxin" else { return }
        switch url.host {
        case "home": path = []
        default: break
        }
    }

    func openNotification(id: String) {
        path = [.detail(id: id)]
    }

    func markPaired() {
        guard !paired else { return }
        UserDefaults.appGroup.set(true, forKey: "opi.paired")
        paired = true
        RelayRegistration.shared.retryNow()
    }

    func insert(_ payload: NotifPayload) {
        items.removeAll { $0.id == payload.i }
        items.insert(NotifItem(payload: payload), at: 0)
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
    }

    func dismiss(ids: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        items.removeAll { ids.contains($0.id) }
        // 2026-12-23：原来只 enqueue + flush()（只走 BLE），没走 HTTP 中继。
        // 手机不在旁边时「划掉」也传不回去，状态栏会一直挂着。
        for id in ids {
            Task { await ActionDelivery.send(.dismiss(id: id), id: id) }
        }
    }

    func dismissAll() {
        dismiss(ids: items.map(\.id))
    }

    func sync(ids: Set<String>) {
        items.removeAll { !ids.contains($0.id) }
    }

    // Rebuild the list from delivered notifications (parses userInfo["opi"]).
    func reload() {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let items = notifications.compactMap { n -> NotifItem? in
                guard let dict = n.request.content.userInfo["opi"] as? [String: Any],
                      let payload = NotifPayload(jsonObject: dict) else { return nil }
                return NotifItem(payload: payload)
            }
            Task { @MainActor in
                var items = items
                if case .detail(let id) = self.path.last,
                   !items.contains(where: { $0.id == id }),
                   let current = self.items.first(where: { $0.id == id }) {
                    items.append(current)
                }
                self.items = items.sorted { $0.payload.w > $1.payload.w }
            }
        }
    }

    func updateStatus(bt: Int, bc: Bool) {
        let s = PhoneStatus(bt: bt, bc: bc, at: Date())
        phoneStatus = s
        store.saveStatus(s)
    }

    func unpair() {
        let oldPairId = PairingKeys.shared.pairId
        let oldSecret = PairingKeys.shared.secret
        UserDefaults.appGroup.set(false, forKey: "opi.paired")
        PendingQueue.shared.clear()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        PhoneLink.shared.disconnect()
        PairingKeys.shared.reset()
        paired = false
        items = []
        phoneStatus = nil
        for kind in SharedStore.Kind.allCases { store.remove(kind) }
        // The new pairId needs a fresh relay registration, and the pairing
        // screen should resume scanning for the phone.
        RelayRegistration.shared.pairingDidReset {
            try? await RelayClient.unregister(pairId: oldPairId, secret: oldSecret)
        }
        PhoneLink.shared.start(state: "active")
    }
}
