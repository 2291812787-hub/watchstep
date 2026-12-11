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
    /// 上次同步给服务器的锚点。变了就立刻重报，不等节流。
    private var lastSyncedAnchor: Date?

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

    /// 最近一次**真收到推送**的时刻。由通知扩展写入（WatchStepNSE）。
    ///
    /// 为什么不直接用 `serverOK`：它只说明「我们 POST 得出去」，说明不了
    /// 「服务器真在推、APNs 真送到了」。服务器进程死了但端口没死、证书过期、
    /// 设备 token 失效 —— 这几种 serverOK 全是 true，却一条都推不过来。
    /// 有了这个时刻，本地链就能判断「推送是不是真的在投」，而不是猜。
    /// 扩展和主 App 写入的是同一个 UserDefaults（同一 App 组），所以能用。
    static let lastPushKey = "ws.lastPushAt"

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

    /// 推送这条路**确定在用**：最近一次 `plan()` POST 拿到了 2xx。
    ///
    /// ⚠️ 2026-12-10 深夜改。原来这里靠扩展写入的 `ws.lastPushAt` 做判据，
    /// **但扩展和主 App 没有共享 UserDefaults（没有 App Group 授权）**，
    /// 扩展写的是它自己的容器，主 App 永远读不到 —— 于是那个键永远是 nil，
    /// `pushAlive` 永远是 false，本地永远接管。
    /// **这就是"本地一个都压不下去"的根因**（`/diag` 里 23:08~23:17 每条
    /// 都有 NSE_FIRED 证明扩展在跑，本地却照样排）。
    ///
    /// 现在换成主 App 自己一手就能拿到的证据：`plan()` 每轮 tick 都 POST 到
    /// 服务器，拿到 2xx 就说明服务器活着、地址通、我们能推。`serverOK` 记的就是它。
    /// 服务器活着 → 它每 tick 都在推；本地不再重复投递。
    func pushAlive(maxAge: TimeInterval) -> Bool {
        guard serverOK else { return false }
        guard let last = lastPlanAt else { return false }
        return Date().timeIntervalSince(last) <= maxAge
    }

    /// 每轮 tick 都调用一次：把**当前锚点**同步给服务器。
    ///
    /// 2026-12-11：以前只有 `.nudge` 分支会 `plan()`。用户看到的问题正是：
    /// 主 App 判定走够、重置成新一轮（界面显示"已坐 6 分钟"），但
    /// **服务器不知道**，它还在按旧锚点推上一轮的时间。
    /// 「结束靠手表」要成立，手表就必须**每次把锚点告诉服务器**，
    /// 而不只是"该催的时候顺手带一句"。
    ///
    /// 节流：锚点没变就 3 分钟一次（够用，服务器自己有窗口判断）；
    /// 锚点变了立刻报，不等节流。
    func sync(anchor: Date, target: Int, tickMinutes: Int, windowMinutes: Int,
              activeFrom: Int = 480, activeTo: Int = 1440) {
        // 先补发上次没送到的那条。断网时走够的那次上报就是这样找回来的。
        flushPending()
        let changed = lastSyncedAnchor.map { abs($0.timeIntervalSince(anchor)) > 5 } ?? true
        if !changed, let last = lastPlanAt, Date().timeIntervalSince(last) < 180 { return }
        lastSyncedAnchor = anchor
        plan(anchor: anchor, target: target, tickMinutes: tickMinutes,
             windowMinutes: windowMinutes, activeFrom: activeFrom, activeTo: activeTo,
             force: changed)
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

    /// 上报的「最后一条还没送到」的请求。
    ///
    /// 2026-12-11：用户发现手表断网时**根本没有上报通道** —— 走够那一刻的
    /// `plan` 直接失败，且没有任何补发机制。服务器于是永远拿不到新锚点，
    /// 会一直按旧锚点推（用户看到的「主界面已经新一轮，通知还在催上一轮」）。
    ///
    /// 现在：POST 失败就把它存进 UserDefaults，之后每次 tick 都先尝试补发；
    /// 成功送到才清除。只存**最新一条**就够了 —— 锚点是覆盖语义，
    /// 补发一条最新的，等于把中间所有过期的都追平。
    private static let pendingKey = "ws.pendingPlan"

    private func post(_ body: [String: Any], tag: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        send(data, tag: tag, retryPayload: data)
    }

    /// 发出去；失败就排队等下一次 tick（或本次重试）。
    private func send(_ data: Data, tag: String, retryPayload: Data?) {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        req.httpBody = data
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let ok = err == nil && (200...299).contains(code)
            // 只有真拿到 2xx 才算服务器活着。
            self?.noteHealth(ok)
            NetLog.mark("\(tag) \(code)" + (err == nil ? "" : " err"))
            // 失败就把这条留成待补发（只留最新一条，锚点是覆盖语义）。
            // CANCEL 不排队：取消是「别推了」，补发一条过期的取消没意义。
            if !ok, tag == "PLAN", let payload = retryPayload {
                UserDefaults.standard.set(payload, forKey: Self.pendingKey)
            } else if ok, tag == "PLAN" {
                UserDefaults.standard.removeObject(forKey: Self.pendingKey)
            }
        }.resume()
    }

    /// 每轮 tick 调一次：把上次没送到的 `plan` 补发掉。
    /// 网络一恢复、或者手表重新被唤醒，就靠这一下把服务器拉回正轨。
    func flushPending() {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingKey) else { return }
        // 先清掉，避免回调里再次排队造成死循环；失败会在回调里重新写回。
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        send(data, tag: "PLAN_RETRY", retryPayload: data)
    }
}
