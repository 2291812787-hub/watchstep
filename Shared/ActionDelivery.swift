// 手表 -> 手机的「回复/允许」上行。
//
// 2026-12-25 第三版：前两版都失败，服务器端证实手表累计只发过 5 个请求
// （3 次 register、2 次 unregister），一条 /v1/push 都没有。
// 所以失败点在「发出去之前」，而不是网络。
//
// 这一版每一段都打日志（NSLog 进 Console / 设备日志），目的是**定位**而不是修：
//   ① 收到动作了吗
//   ② 加密成功了吗
//   ③ HTTP 发出去了吗、返回什么
//   ④ 还在等什么
// 定位到具体哪一步之后，再针对性修，不再盲改。
import Foundation
import UserNotifications

enum ActionDelivery {

    enum Result {
        case sent
        case bleOnly
        case queued
        case encodeFailed   // 连消息都编不出来（以前静默吞掉）
        case sealFailed     // 加密失败（最可疑：以前完全无日志）
    }

    private static let maxAge: TimeInterval = 10 * 60

    @discardableResult
    static func send(_ message: BLEMessage, id: String) async -> Result {
        let tag = "[opi-action \(id.prefix(8))]"
        NSLog("\(tag) ENTER")

        // ① 编码
        guard let plaintext = try? message.encode() else {
            NSLog("\(tag) encode FAILED — 消息结构有问题")
            return .encodeFailed
        }
        NSLog("\(tag) encoded \(plaintext.count) bytes")

        // ② 先落本地
        PendingQueue.shared.enqueue(message, id: id)
        NSLog("\(tag) queued locally, count=\(PendingQueue.shared.count)")

        // ③ 加密（这一步以前静默失败，是最大嫌疑）
        guard let key = Optional(PairingKeys.shared.encKey) else {
            NSLog("\(tag) encKey missing")
            return .sealFailed
        }
        guard let sealed = try? OpiCrypto.seal(plaintext, using: key) else {
            NSLog("\(tag) seal FAILED — 加密抛错，密钥可能有问题")
            return .sealFailed
        }
        NSLog("\(tag) sealed \(sealed.count) bytes")

        // ④ 发 HTTP
        let pair = PairingKeys.shared.pairId
        NSLog("\(tag) POST /v1/push pair=\(pair.prefix(6)) url=\(RelayClient.debugURL)")
        let ok = await RelayClient.sendAction(
            pairId: pair,
            secret: PairingKeys.shared.secret,
            id: id,
            cipher: OpiCrypto.base64url(sealed),
        )
        NSLog("\(tag) HTTP result = \(ok)")
        if ok {
            PendingQueue.shared.remove(id: id)
            return .sent
        }

        // ⑤ 退回 BLE
        let bleOK = await MainActor.run { () -> Bool in
            PhoneLink.shared.start(state: "active")
            PhoneLink.shared.flush()
            return PhoneLink.shared.canWrite
        }
        NSLog("\(tag) BLE canWrite = \(bleOK)")
        if bleOK { return .bleOnly }

        NSLog("\(tag) all paths failed -> queued")
        return .queued
    }

    static func flushQueue() async {
        let now = Date()
        let items = PendingQueue.shared.due(olderThan: nil, newerThan: now.addingTimeInterval(-maxAge))
        NSLog("[opi-action] flushQueue: \(items.count) pending")
        for item in items {
            guard let plaintext = try? item.message?.encode() ?? Data() else { continue }
            guard let sealed = try? OpiCrypto.seal(plaintext, using: PairingKeys.shared.encKey) else {
                NSLog("[opi-action] flush seal failed for \(item.id.prefix(8))")
                continue
            }
            let ok = await RelayClient.sendAction(
                pairId: PairingKeys.shared.pairId,
                secret: PairingKeys.shared.secret,
                id: item.id,
                cipher: OpiCrypto.base64url(sealed),
            )
            NSLog("[opi-action] flush \(item.id.prefix(8)) -> \(ok)")
            if ok { PendingQueue.shared.remove(id: item.id) }
        }
        PendingQueue.shared.dropExpired(olderThan: now.addingTimeInterval(-maxAge))
    }
}