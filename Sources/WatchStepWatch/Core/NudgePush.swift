import Foundation

/// 把「这一轮催命」交给服务器去推。
///
/// 本地预排的通知，正文在排进去那一刻就冻住了：表睡着时没有进程能在它弹出
/// 来之前改一行字，所以「还差 140 步」会一直重复到这一轮结束。
/// 服务器每 3 分钟推一条，手表上的通知扩展 WatchStepNSE 在**投递的那一刻**
/// 现查 CMPedometer，把正文换成此刻真实的剩余步数。
final class NudgePush {
    static let shared = NudgePush()

    private let endpoint = URL(string: "https://watch.webchangming.top/nudge")!
    private let tokenKey = "ws.apnsToken"
    private var lastPlanAt: Date?

    // MARK: - 服务器是不是还活着

    /// 最近一次上报的结果。false = 这条路不通（DNS / 断网 / 5xx / 超时）。
    ///
    /// 唯一的用途：决定「本地那条」要不要顶上来。
    /// 4.28 曾经为了消灭「一条提醒响两次」把本地链整个关掉，结果是单点依赖 ——
    /// 长明那台机器一重启（plans 只在内存里，见 nudge_srv.mjs 的注释），
    /// 服务器静默，本地又被自己关掉了，用户就只剩「笨的那条在响」或者干脆没声。
    /// 现在两条都在，但可见的只有一条：本地链推迟 `WatchEngine.chainGrace` 秒，
    /// 推送先到时由通知扩展把同刻的本地槽位摘掉（WatchStepNSE.dropLocalChain）。
    private let healthLock = NSLock()
    private var _serverOK = true

    /// 还没报过就当它好 —— 别一开机就本地轰炸。
    var serverOK: Bool {
        healthLock.lock()
        defer { healthLock.unlock() }
        return _serverOK
    }

    private func noteHealth(_ ok: Bool) {
        healthLock.lock()
        _serverOK = ok
        healthLock.unlock()
    }

    func token() -> String? {
        UserDefaults.standard.string(forKey: tokenKey)
    }

    func setToken(_ hex: String) {
        guard !hex.isEmpty else { return }
        UserDefaults.standard.set(hex, forKey: tokenKey)
        NetLog.mark("APNS token " + String(hex.suffix(8)))
    }

    /// 进入催命状态时调用。节流：同一轮 45 秒内只报一次。
    func plan(anchor: Date, target: Int, tickMinutes: Int, windowMinutes: Int, force: Bool = false) {
        guard let t = token(), !t.isEmpty else { return }
        if !force, let last = lastPlanAt, Date().timeIntervalSince(last) < 45 { return }
        lastPlanAt = Date()
        let body: [String: Any] = [
            "token": t,
            "anchor": anchor.timeIntervalSince1970,
            "target": target,
            "tickMinutes": tickMinutes,
            "windowMinutes": windowMinutes
        ]
        post(body, tag: "PLAN")
    }

    /// 走够了 —— 让服务器停止再推。
    func cancel() {
        guard let t = token(), !t.isEmpty else { return }
        lastPlanAt = nil
        post(["token": t, "cancel": true], tag: "CANCEL")
    }

    private func post(_ body: [String: Any], tag: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        req.httpBody = data
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            // 只有真拿到 2xx 才算服务器活着。3xx/4xx/5xx/超时一律当死 ——
            // 宁可多响一条本地提醒，也不要静默。
            self?.noteHealth(err == nil && (200...299).contains(code))
            NetLog.mark("\(tag) \(code)" + (err == nil ? "" : " err"))
        }.resume()
    }
}
