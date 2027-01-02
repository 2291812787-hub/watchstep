import Foundation

/// 和服务器打交道 —— **只发四个动作，不做任何判断**。
///
/// ────────────────────────────────────────────────
/// 设计原则（用户定的）：
///   本地说了算。服务器只管定时。
/// ────────────────────────────────────────────────
///
/// 服务器不知道这一轮从几点开始、不知道你走了几步、不知道该不该催。
/// 它只会：收到「开始」就定个闹钟，收到「结束」就取消，收到「暂停」就闭嘴。
///
/// 所以这里也只有四个方法，一一对应：
///   - `roundStart(window:tick:target:)`  新一轮开始 → 服务器 window 秒后叫我
///   - `roundEnd()`                       这一轮结束 → 取消闹钟
///   - `roundPause(until:)`               暂停到某个绝对时刻
///   - `roundResume()`                    提前恢复
///
/// **没有锚点、没有 drift、没有 restart、没有"服务器确认"这套东西。**
/// 之前那些都是为了修补"服务器自己判断该不该催"而生的，
/// 现在服务器不判断了，它们全部不需要。
final class NudgePush {
    static let shared = NudgePush()

    private let endpoint = URL(string: "https://watch.webchangming.top/round")!
    private let tokenKey = "ws.apnsToken"

    /// 上一个动作还没送达时，存最新的那条，下一次 tick 补发。
    ///
    /// 为什么还要补发：走满那一刻如果断网，「这一轮结束」就丢了，
    /// 服务器会一直催下去（12-31 用户实拍过两次）。
    /// 锚点/动作都是覆盖语义，只留最新一条就够。
    private static let pendingKey = "ws.pendingRound"

    /// 最近一次上报是否成功。决定本地兜底要不要顶上来。
    private let healthLock = NSLock()
    private var _serverOK = true

    var serverOK: Bool {
        healthLock.lock()
        defer { healthLock.unlock() }
        return _serverOK
    }

    /// 最近一次真收到推送的时刻（由通知扩展写入，App Group 共享）。
    static let lastPushKey = "ws.lastPushAt"

    /// 推送这条路是不是真的在用。
    ///
    /// 现在只需要一个判据：**最近有没有真收到推送**。
    /// 以前用"服务器口头确认"是错的（那次是 2026-12-11，第三次改才修对），
    /// 因为服务器确认了也可能推不出去；反过来，真收到推送就说明一定通。
    func pushAlive(maxAge: TimeInterval) -> Bool {
        guard serverOK else { return false }
        let d = UserDefaults(suiteName: "group.top.webchangming.step")
            ?? UserDefaults.standard
        guard let last = d.object(forKey: Self.lastPushKey) as? Date else { return false }
        return Date().timeIntervalSince(last) <= maxAge
    }

    private func noteHealth(_ ok: Bool) {
        healthLock.lock()
        let changed = (_serverOK != ok)
        _serverOK = ok
        healthLock.unlock()
        if changed {
            DispatchQueue.main.async { WatchEngine.shared.tick(force: true) }
        }
    }

    // MARK: - Token

    func token() -> String? {
        UserDefaults.standard.string(forKey: tokenKey)
    }

    func setToken(_ hex: String) {
        guard !hex.isEmpty else { return }
        UserDefaults.standard.set(hex, forKey: tokenKey)
        NetLog.mark("APNS token " + String(hex.suffix(8)))
    }

    // MARK: - 四个动作

    /// 新一轮开始。服务器会在 `window` 秒后第一次叫我，之后每 `tick` 秒一条。
    func roundStart(window: TimeInterval, tick: TimeInterval, target: Int) {
        post([
            "token": token() ?? "",
            "action": "start",
            "window": Int(window),
            "tick": Int(tick),
            "target": target,
        ], tag: "START")
    }

    /// 这一轮结束（走满 / 手动归零 / 关掉）。
    /// 服务器收到就不再推，安静等下一单。
    func roundEnd() {
        post([
            "token": token() ?? "",
            "action": "end",
        ], tag: "END")
    }

    /// 暂停到某个**绝对时刻**。
    ///
    /// 为什么要绝对时间而不是"暂停 N 分钟"：
    /// 暂停期间手表可能整个冻住，发不出第二个信号。
    /// 用绝对时刻，服务器自己到点恢复，不依赖手表再发一次。
    func roundPause(until: Date) {
        post([
            "token": token() ?? "",
            "action": "pause",
            "until": Int(until.timeIntervalSince1970),
        ], tag: "PAUSE")
    }

    /// 提前恢复（用户手动点了恢复）。
    func roundResume() {
        post([
            "token": token() ?? "",
            "action": "resume",
        ], tag: "RESUME")
    }

    // MARK: - 发送与补发

    private func post(_ body: [String: Any], tag: String) {
        guard let t = body["token"] as? String, !t.isEmpty else {
            NetLog.mark("\(tag) 跳过：还没有 token")
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        send(data, tag: tag)
    }

    private func send(_ data: Data, tag: String) {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        req.httpBody = data

        URLSession.shared.dataTask(with: req) { [weak self] respData, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let ok = err == nil && (200...299).contains(code)
            self?.noteHealth(ok)
            NetLog.mark("\(tag) \(code)" + (err == nil ? "" : " err"))

            if ok {
                // 成功了：清掉待补发（如果这条就是最新的）
                if let raw = UserDefaults.standard.data(forKey: Self.pendingKey),
                   raw == data {
                    UserDefaults.standard.removeObject(forKey: Self.pendingKey)
                }
            } else {
                // 失败：存下来，下一次 tick 补发。
                // 只存最新一条 —— 这四个动作都是覆盖语义。
                UserDefaults.standard.set(data, forKey: Self.pendingKey)
            }
        }.resume()
    }

    /// 每轮 tick 调一次：把上次没送到的动作补发掉。
    func flushPending() {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingKey) else { return }
        // 先清，避免回调里再次排队造成死循环；失败会在回调里重新写回
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        send(data, tag: "RETRY")
    }

    // MARK: - 自检用

    var serverConfirmedText: String {
        guard serverOK else { return "上次上报失败" }
        let d = UserDefaults(suiteName: "group.top.webchangming.step")
            ?? UserDefaults.standard
        guard let last = d.object(forKey: Self.lastPushKey) as? Date else {
            return "还没收到过推送"
        }
        let s = Int(Date().timeIntervalSince(last))
        if s < 90 { return "\(s) 秒前收到推送" }
        if s < 5400 { return "\(s / 60) 分钟前收到推送" }
        return "\(s / 3600) 小时前收到推送"
    }
}