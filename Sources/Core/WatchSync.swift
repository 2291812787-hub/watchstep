import Foundation
import WatchConnectivity

// MARK: - 手表 → 手机

/// 手表只用 reachability 或 applicationContext 把这一次的记录送出去，不做网络请求：
/// 手表上没必要配服务器口令，网络由 iPhone 负责。
/// 送不出去也不丢 —— 记录先存在手表本地，下次连上再发。
enum WCSessionShim {
    static func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.activate()
    }

    @discardableResult
    static func send(_ p: SubmitPayload) -> Bool {
        guard WCSession.isSupported() else { return false }
        let s = WCSession.default
        guard s.activationState == .activated else { return false }
        #if os(watchOS)
        guard s.isCompanionAppInstalled else { return false }
        #endif
        guard let data = try? JSONEncoder().encode(p) else { return false }
        if s.isReachable {
            s.sendMessageData(data, replyHandler: nil, errorHandler: nil)
        } else {
            s.transferUserInfo(["payload": data.base64EncodedString()])
        }
        return true
    }
}