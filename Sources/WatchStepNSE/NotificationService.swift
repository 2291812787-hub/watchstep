import UserNotifications
import CoreMotion
import Foundation

/// 通知到达**这一刻**现查步数，把正文改写成真实的剩余步数。
///
/// 为什么非要有它：手表上预排的通知，正文在排进去那一刻就冻住了，
/// 表睡着的时候没有任何进程能在弹出前改它 —— 所以「还差 140 步」会一路重复到
/// 你已经走够。这个扩展由系统在通知投递前拉起，是唯一能拿到「此刻」的时机。
///
/// 数据来源用 CMPedometer：小组件扩展里已经证明可用（同一个 App 的步数权限）。
final class NotificationService: UNNotificationServiceExtension {

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var best: UNMutableNotificationContent?
    private let pedometer = CMPedometer()
    private var finished = false

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()
        best = content

        let info = request.content.userInfo
        guard let anchor = Self.number(info["anchor"])?.doubleValue, anchor > 0 else {
            // 不是催命推送（比如腕信那条测试消息）：原样放行
            deliver(content)
            return
        }
        let target = Int(Self.number(info["target"])?.doubleValue ?? 150)
        // 与主 App 的判定口径一致：本轮起点到现在的累计步数，只增不减。
        // 以前用「最近 window 分钟」滑动窗口，窗口一滑早期步数就掉出去，
        // 于是出现「差 21 步」→ 3 分钟后「差 50 步」的倒车。
        let devToken = (info["dev"] as? String) ?? ""
        let cancelURL = info["cancel"] as? String

        // 系统给 30 秒，但尽量在 6 秒内结束：通知得赶紧弹出来
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let now = Date()
            let from = anchor
            let steps = self.steps(from: Date(timeIntervalSince1970: from), to: now)

            DispatchQueue.main.async {
                if let steps {
                    self.apply(steps: steps, target: target, anchor: anchor, into: content)
                    if steps >= target, let cancelURL, let url = URL(string: cancelURL) {
                        Self.cancelServer(url, dev: devToken)
                    }
                } else {
                    // 读不到就不说数字 —— 宁可含糊，不说假话
                    content.title = "该起身走走了"
                    content.body = "点开看本轮进度"
                }
                self.deliver(content)
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let best { deliver(best) }
    }

    // MARK: - 文案

    private func apply(steps: Int, target: Int, anchor: TimeInterval?, into content: UNMutableNotificationContent) {
        if steps >= target {
            content.title = "本轮完成 ✓"
            content.body = "已走 \(steps) 步（目标 \(target)），停催，歇一会儿再说"
            return
        }
        let remaining = target - steps
        // 75 步 ≈ 1 分钟正常步行
        let minutes = max(1, Int((Double(remaining) / 75.0).rounded(.up)))
        content.title = "还差 \(remaining) 步"
        // 本轮已坐时长 = 本轮起点到现在，扣掉这段时间里实际走路的部分
        var parts: [String] = ["本轮 \(steps) / \(target)"]
        if let a = anchor {
            let elapsed = max(0.0, Date().timeIntervalSince(Date(timeIntervalSince1970: a)))
            let walked = Double(steps) / 75.0 * 60.0
            let sitting = Int((max(0.0, elapsed - walked)) / 60.0)
            parts.append("已坐 \(sitting) 分")
        }
        parts.append("走约 \(minutes) 分")
        content.body = parts.joined(separator: " · ")
    }

    // MARK: - 工具

    private static func number(_ v: Any?) -> NSNumber? {
        if let n = v as? NSNumber { return n }
        if let d = v as? Double { return NSNumber(value: d) }
        if let i = v as? Int { return NSNumber(value: i) }
        if let s = v as? String { return Double(s).map { NSNumber(value: $0) } }
        return nil
    }

    private func steps(from start: Date, to end: Date) -> Int? {
        guard CMPedometer.isStepCountingAvailable(), end > start else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: Int?
        pedometer.queryPedometerData(from: start, to: end) { data, _ in
            if let data { result = data.numberOfSteps.intValue }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        return result
    }

    private func deliver(_ content: UNNotificationContent) {
        guard !finished else { return }
        finished = true
        contentHandler?(content)
        contentHandler = nil
    }

    /// 走够了就让服务器别再推了（扩展自己也能发请求，别指望 App 醒来）
    private static func cancelServer(_ url: URL, dev: String) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 扩展里没有 token，只能靠服务器推下来的 dev 字段回报。
        // restart：这一轮结束，但从此刻起开新一轮 —— 不是彻底停推。
        // 如果只是 cancel，走够一次之后就再也不提醒了，直到手表重新打开 App。
        let body = "{\"restart\":1,\"token\":\"" + dev + "\"}"
        req.httpBody = body.data(using: .utf8)
        req.timeoutInterval = 4
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
    }
}
