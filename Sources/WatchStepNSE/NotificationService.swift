import UserNotifications
import CoreMotion
import Foundation

/// 服务器推送到达时做两件事：
///   1. 撤掉本地预排链里「这一次」要响的那条 —— 保证同一刻只有一条通知
///   2. 用此刻真实的步数改写正文 —— 保证数字是活的，不是排程时冻死的
///
/// 撤链必须靠**绝对时刻**。历史上用 UNTimeIntervalNotificationTrigger 时，
/// 系统只存相对时长，扩展拿不到真实 fireAt，所以按时间窗口撤永远落空
/// （诊断里 NSE_DROP 只成功过一次）。现在链槽位改用日历触发器，
/// nextTriggerDate() 直接给出绝对时刻，窗口才真正对得上。
final class NotificationService: UNNotificationServiceExtension {

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?
    private let pedometer = CMPedometer()

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler

        let info = request.content.userInfo
        let target = max(1, (info["target"] as? Int) ?? 150)
        let grace = (info["grace"] as? Double) ?? 40.0
        let anchorEpoch = (info["anchor"] as? Double) ?? 0

        let content = request.content.mutableCopy() as? UNMutableNotificationContent
        self.bestAttempt = content

        // 1) 先撤本地那条：它排在网格点之后 grace 秒，我们有整整 grace 秒可以撤
        let deadline = DispatchTime.now() + 8.0
        let gate = DispatchGroup()
        gate.enter()
        Self.dropLocalChain(around: Date(), grace: grace) {
            gate.leave()
        }
        _ = gate.wait(timeout: deadline)

        // 2) 再拿真实步数改写正文
        let finish = {
            contentHandler(self.bestAttempt ?? request.content)
            self.contentHandler = nil
        }

        guard let content else { finish(); return }

        let now = Date()

        // 走够了就不催，直接改成本轮完成；顺便让服务端开下一轮
        let anchor = anchorEpoch > 0 ? Date(timeIntervalSince1970: anchorEpoch) : now

        pedometer.queryPedometerData(from: anchor, to: now) { data, _ in
            let steps = data?.numberOfSteps.intValue ?? 0
            let remaining = max(0, target - steps)

            if steps >= target {
                content.title = "本轮完成 ✓"
                content.body = "已走够 \(target) 步，重新计时。"
                Self.notifyRestart(token: info["token"] as? String)
            } else {
                // 文案与 NudgeText.swift 保持同步
                content.title = "该起身走走了"
                let sitting = max(1, Int(now.timeIntervalSince(anchor) / 60))
                content.body = "本轮还差 \(remaining) 步（\(steps)/\(target)）· 已坐 \(sitting) 分钟"
            }
            self.bestAttempt = content
            finish()
        }

        // 兜底：CoreMotion 迟迟不回也要把通知放出去，别让系统杀掉扩展
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) {
            if self.contentHandler != nil { finish() }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttempt {
            contentHandler(bestAttempt)
            self.contentHandler = nil
        }
    }

    // MARK: - 撤掉同一刻的本地预排链

    /// 窗口 `[now - 20, now + grace + 20]`：
    /// 本地那条排在网格点 + grace，所以它落在窗口上界内；
    /// 下界留 20 秒容忍推送本身的网络抖动（推送到得比网格点晚一点）。
    private static func dropLocalChain(around now: Date, grace: Double,
                                      completion: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let lower = now.addingTimeInterval(-20)
            let upper = now.addingTimeInterval(grace + 20)

            var doomed: [String] = []
            for r in requests where r.identifier.hasPrefix("ws.nudge.c") {
                guard let fireAt = r.nextFireDate else { continue }
                if fireAt >= lower && fireAt <= upper {
                    doomed.append(r.identifier)
                }
            }

            guard !doomed.isEmpty else { completion(); return }
            center.removePendingNotificationRequests(withIdentifiers: doomed)

            // 诊断：撤了几条，用来判断窗口有没有真的命中
            Self.ping("NSE_DROP", extra: ["n": doomed.count, "grace": Int(grace)])
            completion()
        }
    }

    // MARK: - 走够后让服务端开新一轮

    private static func notifyRestart(token: String?) {
        guard let token, !token.isEmpty,
              let url = URL(string: "https://watch.webchangming.top/nudge") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 8
        req.httpBody = try? JSONSerialization.data(
            withJSONObject: ["restart": 1, "ws": 1, "token": token])
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - 诊断

    private static func ping(_ event: String, extra: [String: Any] = [:]) {
        guard let url = URL(string: "https://watch.webchangming.top/diag") else { return }
        var body: [String: Any] = ["event": event, "device": "nse", "ts": Date().timeIntervalSince1970]
        for (k, v) in extra { body[k] = v }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 5
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req).resume()
    }
}

private extension UNNotificationRequest {
    /// 绝对投递时刻。日历触发器直接给日期；老的时间间隔触发器只能按
    /// 「现在 + 剩余时长」近似 —— 这正是不再用它的原因。
    var nextFireDate: Date? {
        if let cal = trigger as? UNCalendarNotificationTrigger {
            return cal.nextTriggerDate()
        }
        if let t = trigger as? UNTimeIntervalNotificationTrigger {
            return t.nextTriggerDate()
        }
        return nil
    }
}
