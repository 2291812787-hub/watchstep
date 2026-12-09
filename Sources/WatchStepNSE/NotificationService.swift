import UserNotifications
import CoreMotion
import Foundation

/// 服务器推送到达时做三件事：
///   1. 撤掉本地预排链里「这一次」要响的那条 —— 保证同一刻只有一条通知
///   2. 用此刻真实的步数改写正文 —— 保证数字是活的，不是排程时冻死的
///   3. 判定「走够」并**把新一轮真正推起来** —— 服务端 anchor 跟着前进
///
/// 4.34 修的两个死循环根因：
///   · 以前 `notifyRestart` 是 `dataTask().resume()`，紧接着就调 contentHandler，
///     系统立刻回收扩展 → 请求发不出去 → 服务端 anchor 永远停在旧值 →
///     下一次推送又算出「已走够」→ 无限「本轮完成 ✓」。现在用信号量**等它发出**。
///   · 以前直接用 payload 里的 anchor 当起算点。anchor 一旦陈旧（几小时前），
///     `queryPedometerData(from: 几小时前)` 必然 >= target → 恒定「已走够」。
///     现在起算点最多回看一个 window（30 分钟），并且优先用自己记的更新锚点。
///
/// 撤链必须靠**绝对时刻**。历史上用 UNTimeIntervalNotificationTrigger 时，
/// 系统只存相对时长，扩展拿不到真实 fireAt，所以按时间窗口撤永远落空
/// （诊断里 NSE_DROP 只成功过一次）。现在链槽位改用日历触发器，
/// nextTriggerDate() 直接给出绝对时刻，窗口才真正对得上。
final class NotificationService: UNNotificationServiceExtension {

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?
    private let pedometer = CMPedometer()

    /// 扩展自己的 UserDefaults 是持久的，但**和主 App 不共享**（没有 App Group 授权）。
    /// 它只用于一件事：记住「我已经判定走够、新一轮从这里开始」。
    /// 这样即使 restart 请求没送达服务端，下次推送也不会再拿旧 anchor 说「已走够」。
    private enum Local {
        static let defaults = UserDefaults.standard
        static let anchorKey = "ws.nse.anchor"
        static var anchor: Date? { defaults.object(forKey: anchorKey) as? Date }
        static func setAnchor(_ d: Date) { defaults.set(d, forKey: anchorKey) }
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler

        let info = request.content.userInfo
        let target = max(1, (info["target"] as? Int) ?? 150)
        let grace = (info["grace"] as? Double) ?? 40.0
        let windowMin = max(1, (info["window"] as? Int) ?? 30)
        let anchorEpoch = (info["anchor"] as? Double) ?? 0

        let content = request.content.mutableCopy() as? UNMutableNotificationContent
        self.bestAttempt = content

        // 1) 先撤本地那条：它排在网格点之后 grace 秒，我们有整整 grace 秒可以撤
        let gate = DispatchGroup()
        gate.enter()
        Self.dropLocalChain(around: Date(), grace: grace) {
            gate.leave()
        }
        _ = gate.wait(timeout: DispatchTime.now() + 6.0)

        // 2) 再拿真实步数改写正文
        let finish = {
            contentHandler(self.bestAttempt ?? request.content)
            self.contentHandler = nil
        }

        guard let content else { finish(); return }

        let now = Date()

        // 起算点：payload 的 anchor 与「我自己记下的上一轮结束时刻」取较新的那个
        let payloadAnchor = anchorEpoch > 0 ? Date(timeIntervalSince1970: anchorEpoch) : now
        let anchor = max(payloadAnchor, Local.anchor ?? .distantPast)

        // 最多只看最近一个 window。anchor 陈旧时这条是安全阀：
        // 否则从几小时前算起的步数永远超过 target，一句话恒定「已走够」。
        let window = TimeInterval(windowMin * 60)
        let from = max(anchor, now.addingTimeInterval(-window))

        pedometer.queryPedometerData(from: from, to: now) { data, _ in
            let steps = data?.numberOfSteps.intValue ?? 0
            let remaining = max(0, target - steps)
            // payload 里设备 token 的键叫 dev（服务端 makePayload 就是这么写的）。
            // 以前这里取 info["token"] —— 永远是 nil，于是 guard 直接返回，
            // restart 一次都没发出去过。这是死循环的另一半原因。
            let token = (info["dev"] as? String) ?? (info["token"] as? String)

            if steps >= target {
                content.title = "走够了"
                content.body = "本轮完成 ✓ 已走够 \(target) 步，重新计时。"

                // 先把自己这笔账记死 —— 这一步是同步的，一定会落盘。
                // 之后哪怕 restart 请求没送出去，下一轮也从这里算。
                Local.setAnchor(now)

                // 再让服务端跟着前进。必须等请求真的发完才交出 contentHandler，
                // 否则系统立刻回收扩展，这个请求就死在半路（上一版的全部问题）。
                Self.notifyRestart(token: token, anchor: now)
            } else {
                content.title = "该起身走走了"
                let sitting = max(1, Int(now.timeIntervalSince(anchor) / 60))
                content.body = "本轮还差 \(remaining) 步（\(steps)/\(target)）· 已坐 \(sitting) 分钟"
            }
            self.bestAttempt = content
            finish()
        }

        // 兜底：CoreMotion 迟迟不回也要把通知放出去，别让系统杀掉扩展
        DispatchQueue.main.asyncAfter(deadline: .now() + 18.0) {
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

    /// 同步等到请求结束（成功、失败都算），最长 5 秒。
    /// 扩展在这里多占几秒是值得的：这条请求就是「新一轮」本身。
    private static func notifyRestart(token: String?, anchor: Date) {
        guard let token, !token.isEmpty,
              let url = URL(string: "https://watch.webchangming.top/nudge") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 5
        req.httpBody = try? JSONSerialization.data(
            withJSONObject: [
                // 服务端只认 cancel/stop 才进「这一轮结束」分支，
                // 光有 restart 会被当成普通 plan 请求 —— 又一个一直没生效的原因。
                "cancel": 1,
                "restart": 1,
                "ws": 1,
                "token": token,
                "anchor": anchor.timeIntervalSince1970,
            ])

        let sem = DispatchSemaphore(value: 0)
        // 用引用类型装状态：Swift 6 里在 @Sendable 闭包里改 var 是编译错误。
        final class Box: @unchecked Sendable { var status = -1 }
        let box = Box()
        let task = URLSession.shared.dataTask(with: req) { _, resp, _ in
            box.status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 5.0)
        let status = box.status

        // 记一笔：到底送没送到。下次一条 push 就能看出来。
        ping("NSE_RESTART", extra: ["status": status])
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
