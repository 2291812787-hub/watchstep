// 手表 -> 手机的「回复/允许」上行。
//
// 2026-12-14：原来只有 PendingQueue + BLE 一条路。watchOS 在通知动作里起前台 App
// 再连 BLE 并不可靠（App 还没跑起来动作就结束了），所以点「允许」永远是「点了没反应」。
// 现在改为：先 HTTP 进中继收件箱，手机轮询取回执行；BLE 仍然保留作为次选。
import Foundation
import UserNotifications

enum ActionDelivery {
    /// 把一条动作消息（.action / .dismiss）同时尝试两条路。
    /// - Parameter message: 已构造好的 BLEMessage
    /// - Returns: true 表示至少一条路有把握送达（中继确认 / BLE 已认证）
    @discardableResult
    static func send(_ message: BLEMessage, id: String) async -> Bool {
        // 1) 先落本地队列：进程被系统打死也不会丢。
        PendingQueue.shared.enqueue(message)
        // 2) HTTP 中继（不依赖蓝牙，也不需要手机在旁边）
        var relayOK = false
        if let sealed = try? seal(message) {
            relayOK = await RelayClient.sendAction(
                pairId: PairingKeys.shared.pairId,
                secret: PairingKeys.shared.secret,
                id: id,
                cipher: OpiCrypto.base64url(sealed),
            )
            if relayOK { PendingQueue.shared.removeMessage(message) }
        }
        // 3) BLE：手机正好在旁边时更快，不依赖网络。
        await MainActor.run {
            PhoneLink.shared.start(state: "active")
            PhoneLink.shared.flush()
        }
        return relayOK
    }

    private static func seal(_ message: BLEMessage) throws -> Data? {
        guard let plaintext = try? message.encode() else { return nil }
        return try? OpiCrypto.seal(plaintext, using: PairingKeys.shared.encKey)
    }
}