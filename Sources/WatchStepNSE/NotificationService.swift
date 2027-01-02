import UserNotifications
import CoreMotion
import Foundation

/// 通知扩展 —— **只做翻译，不做判断**。
///
/// ────────────────────────────────────────────────
/// 设计原则（2027-01-02 重写，用户定的）
/// ────────────────────────────────────────────────
///
/// 服务器每 `tick` 秒推一条过来。它不知道这一轮从几点开始、
/// 不知道你走了几步、不知道该不该催 —— 它只是闹钟。
///
/// 这里收到推送后只做一件事：
///   用**手表本地的锚点**查一次步数，把正文填成真实数字。
///
///   · 步数 ≥ 目标 → 「走够了」，同时归零 + 告诉服务器这一轮结束
///   · 步数 <  目标 → 「本轮还差 N 步（X/150）· 已坐 M 分钟」
///
/// **没有任何闸门。** 不判断"锚点够不够新"、不判断"是不是上一轮"、
/// 不吞、不改时间、不拦截呈现。之前那些（NSE_STALE_PUSH / NSE_NEWER_ROUND /
/// NSE_GATED / NSE_EARLY_TEXT / anchorStale / maxPlausible）全部删掉 ——
/// 它们每一个都在"保护"的名义下制造了新故障：
///   · 12-28 差 93 秒被吞 → 整轮一条不响
///   · 12-30 window 单位错 60 倍 → 每一条都放行，弹服务器模板
///   · 01-01 判自己可疑 → 真走满了也不报
///
/// 现在只有一条规则：**读到的步数是多少，就说什么。**
final class NotificationService: UNNotificationServiceExtension {

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?
    private let pedometer = CMPedometer()

    private enum Local {
        static let defaults = UserDefaults.standard

        /// 「真收到推送」的时刻。主 App 用这个判断推送这条路是不是真的在投。
        /// 扩展和主 App 不共享 default，所以主 App 读的是 App Group 那份（下面 SharedKey）。
        static let pushKey = "ws.lastPushAt"
        static let sharedPushKey = "ws.lastPushAt"

        static func notePush(_ d: Date) {
            defaults.set(d, forKey: pushKey)
            // 同时写进 App Group，主 App 才读得到
            if let shared = UserDefaults(suiteName: "group.top.webchangming.step") {
                shared.set(d, forKey: sharedPushKey)
            }
        }
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler

        let info = request.content.userInfo
        let target = max(1, (info["target"] as? Int) ?? 150)
        let windowSec = TimeInterval(max(1, (info["window"] as? Int) ?? 1800))

        let content = request.content.mutableCopy() as? UNMutableNotificationContent
        self.bestAttempt = content

        // 记一笔「推送到货了」—— 这是服务器还活着的唯一硬证据
        Local.notePush(Date())

        let finish = {
            contentHandler(self.bestAttempt ?? request.content)
            self.contentHandler = nil
        }

        guard let content else { finish(); return }

        let now = Date()

        // 唯一的起点：**手表本地记的锚点**。
        //
        // 服务器不传锚点过来（它根本不该知道）。如果本地没有
        // （首装 / 数据被清），就用 "now - window"，给一个"刚过一轮"的语义，
        // 比什么都算不出来要好。
        let anchor = SharedState.anchor ?? now.addingTimeInterval(-windowSec)
        let age = now.timeIntervalSince(anchor)

        // 高精度查询「这一轮走了多少步」。
        //
        // 不用 Settings 里的 5 秒缓存那套：这里只查一次，要的是此刻的真值。
        pedometer.queryPedometerData(from: anchor, to: now) { [weak self] data, err in
            guard let self else { return }

            let steps = data?.numberOfSteps.intValue ?? 0
            let remain = max(0, target - steps)

            Self.ping("NSE_FIRED", extra: [
                "steps": steps, "target": target, "remain": remain,
                "age": Int(age), "err": (err as NSError?)?.code ?? 0,
            ])

            if steps >= target {
                // ── 走够了 ──
                content.title = "走够了"
                content.body = "本轮完成 ✓ 已走够 \(target) 步，重新计时。"

                // 本地立刻归零：这是**唯一**的真相来源，不等任何网络。
                // 走 SharedState 的统一入口 —— 它同时清达成标记、轮次 +1，
                // 和主 App 的 AnchorStore.reset 写的是同一份数据，
                // 不会出现"扩展和主 App 各记一套"的老问题。
                SharedState.startNewRound(anchor: now)

                // 告诉服务器：这一轮结束了，新的一轮开始，30 分钟后再叫我
                Self.notify(action: "start", extra: [
                    "window": Int(windowSec),
                    "tick": Int((info["tickSec"] as? Int) ?? 180),
                    "target": target,
                ])

                self.bestAttempt = content
                finish()
            } else {
                // ── 还没走够 ──
                // 正文写真实数字，不写服务器模板。
                content.title = "该起身走走了"
                content.body = "本轮还差 \(remain) 步（\(steps)/\(target)）"
                    + "· 已坐 \(max(1, Int(age / 60))) 分钟"
                self.bestAttempt = content
                finish()
            }
        }

        // 兜底：CoreMotion 迟迟不回也要把通知放出去，别让系统杀掉扩展
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) {
            if self.contentHandler != nil {
                self.bestAttempt = content
                finish()
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttempt {
            contentHandler(bestAttempt)
            self.contentHandler = nil
        }
    }

    // MARK: - 告诉服务器（走够时的"新一轮开始"）

    /// 直接发一个 round 动作。
    ///
    /// 用信号量**等它真的发完**再交出 contentHandler —— 否则系统立刻回收扩展，
    /// 请求死在半路（这是 4.34 修过的老坑，别删这段）。
    private static func notify(action: String, extra: [String: Any] = [:]) {
        let shared = UserDefaults(suiteName: "group.top.webchangming.step")
        guard let token = shared?.string(forKey: "ws.apnsToken"),
              !token.isEmpty,
              let url = URL(string: "https://watch.webchangming.top/round") else { return }

        var body: [String: Any] = ["token": token, "action": action]
        for (k, v) in extra { body[k] = v }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 5
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        final class Box: @unchecked Sendable { var status = -1 }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { _, resp, _ in
            box.status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 4.0)
        ping("NSE_ROUND", extra: ["action": action, "status": box.status])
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

