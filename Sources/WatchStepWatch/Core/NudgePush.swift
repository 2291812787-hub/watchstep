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
    private var lastCancelAt: Date?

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
        let changed = (_serverOK != ok)
        _serverOK = ok
        healthLock.unlock()
        // 通了/断了都要让引擎立刻重排一次：本地链的形态取决于服务器死活
        // （健康时只留一条看门狗，不通时排满 62 条）。不立刻重排的话，
        // 断网后要干等到下一个 60 秒 tick 才补上兜底。
        if changed {
            DispatchQueue.main.async { WatchEngine.shared.tick(force: true) }
        }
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
    ///
    /// `activeFrom` / `activeTo` 是 App 现在的生效时段（零点起的分钟数），
    /// 一起交给服务器：服务器自己看时钟，过了时段就不推 —— 表睡着时没人
    /// 告诉它「该收工了」，只能靠它自己知道。
    func plan(anchor: Date, target: Int, tickMinutes: Int, windowMinutes: Int,
              activeFrom: Int = 480, activeTo: Int = 1440, force: Bool = false) {
        guard let t = token(), !t.isEmpty else { return }
        if !force, let last = lastPlanAt, Date().timeIntervalSince(last) < 45 { return }
        lastPlanAt = Date()
        lastCancelAt = nil
        let body: [String: Any] = [
            "token": t,
            "anchor": anchor.timeIntervalSince1970,
            "target": target,
            "tickMinutes": tickMinutes,
            "windowMinutes": windowMinutes,
            "activeFrom": activeFrom,
            "activeTo": activeTo
        ]
        post(body, tag: "PLAN")
    }

    /// 走够了 / 充电 / 摘下 / 非活动时段 —— 让服务器停止再推。
    ///
    /// 充电时表在充电座上，App 靠常驻会话一直醒着，每 tick 都会走到这里；
    /// 300 秒的节流只是防止把同一条 cancel 打成刷屏。
    func cancel() {
        guard let t = token(), !t.isEmpty else { return }
        if let last = lastCancelAt, Date().timeIntervalSince(last) < 300 { return }
        lastCancelAt = Date()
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
