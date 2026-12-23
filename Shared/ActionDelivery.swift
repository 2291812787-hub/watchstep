// 手表 -> 手机的「回复/允许」上行。
//
// 2026-12-14 第一版：只写本队列 + 试 HTTP，但有个致命问题——
// watchOS 的通知动作回调时间窗口很短（系统只给几秒），
// 一旦 URLSession 在回调里起不到，请求就发不出去，界面永远卡在「正在发送」。
//
// 2026-12-15 v2 改法：
//   1) 消息先落 PendingQueue（本地持久化，App 被杀也不丢）
//   2) 立刻尝试 HTTP，但**带明确超时**，宁可失败也不拖住回调
//   3) 失败时把状态写成「待发」，由 App 前台/后台刷新时补发
//      —— 这才是「一直显示正在发送」的根因：没有补发机制
//   4) BLE 仍作为次选，手机在旁边时更快
import Foundation
import UserNotifications

enum ActionDelivery {

    /// 发送状态，界面据此显示，不再永远卡在「正在发送」。
    enum Result {
        case sent        // 中继确认收下
        case bleOnly     // 中继失败，但蓝牙链路已认证（手机在旁边）
        case queued      // 两条都没成，已存本地，等下次补发
    }

    /// 一个动作在本地最多留多久。超过就不再重试（时效性优先，和服务器 TTL 对齐）。
    private static let maxAge: TimeInterval = 10 * 60

    @discardableResult
    static func send(_ message: BLEMessage, id: String) async -> Result {
        // 1) 先落本地：任何后续失败都不至于丢消息
        PendingQueue.shared.enqueue(message, id: id)

        // 2) HTTP 中继：不依赖蓝牙，手机在不在旁边都行
        if let sealed = seal(message) {
            let ok = await RelayClient.sendAction(
                pairId: PairingKeys.shared.pairId,
                secret: PairingKeys.shared.secret,
                id: id,
                cipher: OpiCrypto.base64url(sealed),
            )
            if ok {
                PendingQueue.shared.remove(id: id)
                return .sent
            }
        }

        // 3) BLE：手机正好在附近时走这条，比网络更快
        let bleOK = await MainActor.run { () -> Bool in
            PhoneLink.shared.start(state: "active")
            PhoneLink.shared.flush()
            return PhoneLink.shared.canWrite
        }
        if bleOK { return .bleOnly }

        // 4) 都没成：留在队列里，等 App 回到前台 / 后台刷新时重发
        NSLog("[opi] action \(id.prefix(8)) queued for retry")
        return .queued
    }

    /// 补发队列里的旧消息。由 App 回到前台、后台刷新时调用。
    /// 超过 maxAge 的直接丢弃——一条过期的回复比没有更糟。
    static func flushQueue() async {
        let now = Date()
        for item in PendingQueue.shared.due(olderThan: nil, newerThan: now.addingTimeInterval(-maxAge)) {
            guard let sealed = seal(item.message) else { continue }
            let ok = await RelayClient.sendAction(
                pairId: PairingKeys.shared.pairId,
                secret: PairingKeys.shared.secret,
                id: item.id,
                cipher: OpiCrypto.base64url(sealed),
            )
            if ok { PendingQueue.shared.remove(id: item.id) }
        }
        PendingQueue.shared.dropExpired(olderThan: now.addingTimeInterval(-maxAge))
    }

    /// 明确返回 Data?，调用方直接 if-let 解包即可（不要再套 try?，否则变成 Data??）。
    private static func seal(_ message: BLEMessage) -> Data? {
        guard let plaintext = try? message.encode() else { return nil }
        return try? OpiCrypto.seal(plaintext, using: PairingKeys.shared.encKey)
    }
}