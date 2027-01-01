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
    /// 上一次真正发出 sync 的时刻。用于同轮去重（日志里出现过一秒内发 3 条 plan）。
    private var lastSyncSentAt: Date?
    /// 服务器**亲口确认**它会为我这一轮推送的时刻（`plan` 回包 active:true）。
    /// `pushAlive` 只认它 —— 见 pushAlive 的注释，前两次判据都是错的。
    private var serverConfirmedAt: Date?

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

    /// 推送这条路**确定在用**：服务器**亲口确认**了它会为我这一轮推。
    ///
    /// 2026-12-11 第二次改（前两次都错了，记在这里免得再犯）：
    /// - 第一次用扩展写的 `ws.lastPushAt` —— **扩展和主 App 不共享 UserDefaults**，
    ///   主 App 永远读不到，判据恒为 false，本地永远接管。
    /// - 第二次用 `lastPlanAt`（POST 成功时刻）—— 但 `sync` 有 180 秒节流，
    ///   锚点没变就不发，于是 `lastPlanAt` 会过期，`pushAlive` 在
    ///   true/false 之间**来回抖**：本地链排满 → 判据变真 → 撤 → 判据再过期 → 又排满。
    ///   抖动过程中撤不干净的远处槽位就到点响了 —— 用户看到的「隔一分钟岔开一条」。
    ///
    /// 现在：判据是**服务器回话里的 `active`**，由 `plan()` 的响应写入
    /// （`noteServerConfirmed`）。这是"服务器亲口说它记下了这一轮、会按时推"，
    /// 不是"我把消息发出去了"。而且 `sync` 改成不节流：每轮 tick 都发一次，
    /// 判据一直在刷新，不会再抖。
    func pushAlive(maxAge: TimeInterval) -> Bool {
        guard serverOK else { return false }
        guard let confirmed = serverConfirmedAt else { return false }
        return Date().timeIntervalSince(confirmed) <= maxAge
    }

    /// 服务器当前是否处于"暂停"状态（我们发过 cancel、还没发 resume）。
    /// PAUSE_V1：sync() 看到它为 true 就会带上 resume 解除暂停。
    private var pausedOnServer = false

    /// RESUME_STICKY_V1（2026-12-17）：服务器确认 `active:true` 才清 resume 标记。
    /// 回 `active:false`（仍在暂停）时保持标记，下一次 sync 继续带 resume 重发，
    /// 直到服务器答应为止 —— 这样一次丢包不会让两端永久失联。
    private func confirmResume(active: Bool) {
        guard pausedOnServer else { return }
        if active {
            pausedOnServer = false
            NetLog.mark("RESUME confirmed by server")
        } else {
            NetLog.mark("RESUME not confirmed (active:false), will retry")
        }
    }

    /// 服务器在 `plan` 响应里回了 `active:true` 时记一笔。
    /// 只在回包明确说"我记下了"时才认，光有 2xx 不算。
    private func noteServerConfirmed(_ active: Bool) {
        if active { serverConfirmedAt = Date() }
        else { serverConfirmedAt = nil }
    }

    /// 自检页用：人话版的"服务器多久前确认过"。
    var serverConfirmedText: String {
        guard let d = serverConfirmedAt else { return "从未确认" }
        let s = Int(Date().timeIntervalSince(d))
        if s < 90 { return "\(s) 秒前" }
        if s < 5400 { return "\(s / 60) 分钟前" }
        return "\(s / 3600) 小时前"
    }

    /// 每轮 tick 都调用一次：把**当前锚点**同步给服务器。
    ///
    /// 2026-12-11：以前只有 `.nudge` 分支会 `plan()`。用户看到的问题正是：
    /// 主 App 判定走够、重置成新一轮（界面显示"已坐 6 分钟"），但
    /// **服务器不知道**，它还在按旧锚点推上一轮的时间。
    /// 「结束靠手表」要成立，手表就必须**每次把锚点告诉服务器**，
    /// 而不只是"该催的时候顺手带一句"。
    ///
    /// 节流：**取消**。以前锚点没变就 180 秒才发一次，结果是
    /// `pushAlive` 的判据（`lastPlanAt`）跟着过期，本地在"排满/撤掉"之间反复抖。
    /// 现在每轮 tick 都发一次（tick 本身已经是 60 秒一次，不算频繁），
    /// 判据永远新鲜，形态就不会抖。锚点变了仍然立刻发。
    func sync(anchor: Date, target: Int, tickMinutes: Int, windowMinutes: Int,
              activeFrom: Int = 480, activeTo: Int = 1440) {
        // 同一轮 tick 里可能被调多次（apply 前后各一次）。1 秒内只发一条 ——
        // 日志里出现过 16:59:45 一秒内 3 条 plan（nextIn 1/1205/1205），
        // 服务端要按最后一条重新对齐，等于自己跟自己抢。
        if let last = lastSyncSentAt, Date().timeIntervalSince(last) < 1, !pausedOnServer {
            return
        }
        // 先补发上次没送到的那条。断网时走够的那次上报就是这样找回来的。
        flushPending()
        lastSyncedAnchor = anchor
        lastSyncSentAt = Date()
        // PAUSE_V1：暂停过之后就显式带 resume，否则服务器会一直保持暂停态。
        // 服务端语义是「暂停期间收到 plan 一律不复活」，恢复必须明确说一句。
        //
        // ★★ RESUME_STICKY_V1（2026-12-17）★★
        // 旧写法是 `pausedOnServer = false` **无条件先清掉**，然后才发请求。
        // 只要那一次恢复请求没送达（服务器正在重启 / 网络抖动 / App 被挂起），
        // 标记就永久丢了 —— 手表从此以为自己已经通知过服务器，再也不带 resume；
        // 而服务端还卡在 paused，所有 plan 一律 ignore。
        // 2026-12-17 实测日志：08:25:21 / 08:26:09 连续 `paused (plan ignored)`，
        // 用户明明已经恢复，服务器却一直不催。
        //
        // 现在：**只有服务器亲口确认 active:true 才清**（见 send 回调里的
        // confirmResume）。没确认就一直带 resume 重发，直到它答应。
        let needResume = pausedOnServer
        plan(anchor: anchor, target: target, tickMinutes: tickMinutes,
             windowMinutes: windowMinutes, activeFrom: activeFrom, activeTo: activeTo,
             force: true, resume: needResume)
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
              activeFrom: Int = 480, activeTo: Int = 1440, force: Bool = false,
              resume: Bool = false) {
        guard let t = token(), !t.isEmpty else { return }
        if !force, let last = lastPlanAt, Date().timeIntervalSince(last) < 45 { return }
        lastPlanAt = Date()
        lastCancelAt = nil
        var body: [String: Any] = [
            "token": t,
            "anchor": anchor.timeIntervalSince1970,
            "target": target,
            "tickMinutes": tickMinutes,
            "windowMinutes": windowMinutes,
            "activeFrom": activeFrom,
            "activeTo": activeTo
        ]
        // PAUSE_V1：服务端暂停期间收到 plan 一律不复活，恢复必须显式 resume。
        if resume { body["resume"] = true }
        post(body, tag: "PLAN")
    }

    /// 走够了 / 充电 / 摘下 / 非活动时段 —— 让服务器**暂停**推送。
    ///
    /// PAUSE_V1（2026-12-11）：服务端把 `cancel` 的语义改成了「进入暂停态」，
    /// 暂停期间收到 plan 一律不复活。手表这里只要标记 `pausedOnServer = true`，
    /// 下一次需要推送时 `sync()` 会自动带上 `resume:true` 把它解除。
    ///
    /// 为什么不再用"删掉计划"：用户按暂停后，sync() 每轮 tick 还在发 plan，
    /// 一收到 plan 就把计划重建了 —— 日志铁证 07:03:19 cancel → 07:06:01 push，
    /// 连推几十分钟。暂停必须是**状态**，不是一次动作。
    func cancel() {
        guard let t = token(), !t.isEmpty else { return }
        if let last = lastCancelAt, Date().timeIntervalSince(last) < 300 { return }
        lastCancelAt = Date()
        lastPlanAt = nil
        pausedOnServer = true
        post(["token": t, "cancel": true], tag: "CANCEL")
    }

    /// ★★ WATCH_RESTART_V1（2026-12-26）★★
    ///
    /// 走满 150 步的那一刻，**主动**告诉服务器"新一轮从此刻开始"。
    ///
    /// 这是整个系统最后一个、也是最关键的缺口：
    ///
    /// 在此之前，`restart` 只由**通知扩展**发送 —— 而扩展只在**收到服务器推送时**
    /// 才运行。于是形成死锁：
    ///   服务器按旧锚点推送 → 你走满了 → 但扩展没被唤醒（没收到推送）
    ///   → 没人发 restart → 服务器永远不知道新一轮开始了
    ///   → 它继续按旧锚点算，认为"早就该催了"，于是继续推。
    ///
    /// 用户实测（2026-12-26 13:00~13:15）：
    ///   手表自检页显示「本地仅 kickoff 13:30」，这一轮还剩 16 分钟；
    ///   服务器日志却从 13:00 起就没再收到过任何 restart，
    ///   于是 13:10、13:13 连推两条催促。
    ///   我加的 90 秒 grace 只是把推送推迟，因为 restart 根本不会来。
    ///
    /// 现在：走满瞬间由主 App 直接发 restart，带真实锚点。
    /// 服务端收到后会立刻把 nextAt 重排到 anchor + window，
    /// 90 秒 grace 也就真正有意义了（它在等这条消息）。
    func restart(anchor: Date, target: Int, tickMinutes: Int, windowMinutes: Int,
                 activeFrom: Int, activeTo: Int) {
        guard let t = token(), !t.isEmpty else { return }
        lastPlanAt = Date()
        pausedOnServer = false
        post([
            "token": t,
            "restart": true,
            "anchor": Int(anchor.timeIntervalSince1970),
            "target": target,
            "tickMinutes": tickMinutes,
            "windowMinutes": windowMinutes,
            "activeFrom": activeFrom,
            "activeTo": activeTo,
        ], tag: "RESTART")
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
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let ok = err == nil && (200...299).contains(code)
            // 只有真拿到 2xx 才算服务器活着。
            self?.noteHealth(ok)
            // 关键：解析服务器回包里的 `active`。
            // 这是**服务器亲口说**「我记下了这一轮、我会按时推」的唯一证据。
            // 之前用 POST 成功当判据是错的 —— 那只说明消息发出去了。
            if ok, let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let active = (obj["active"] as? Bool) ?? (obj["ok"] as? Bool) ?? false
                let nextIn = (obj["nextIn"] as? Int) ?? -1
                self?.noteServerConfirmed(active)
                // RESUME_STICKY_V1：只有服务器说「我在替你推」才清 resume 标记。
                // 它回 active:false（还在暂停）就继续带着 resume 重发。
                self?.confirmResume(active: active)
                NetLog.mark("\(tag) confirmed active=\(active) nextIn=\(nextIn)")
            } else if !ok {
                self?.noteServerConfirmed(false)
            }
            NetLog.mark("\(tag) \(code)" + (err == nil ? "" : " err"))
            // 失败就把这条留成待补发（只留最新一条，锚点是覆盖语义）。
            // CANCEL 不排队：取消是「别推了」，补发一条过期的取消没意义。
            // ★★ RESTART_ALSO_QUEUES（2027-01-01）★★
            //
            // 原来这里只对 `tag.hasPrefix("PLAN")` 排队补发。
            // 但 `restart()` 用的 tag 是 **"RESTART"** —— 它**从来没被补发过**。
            //
            // 用户实拍（01-01 16:33 → 17:13）：
            //   16:33 主 App 判走够（steps=203），restart 发出去但没送到
            //   16:33~17:13 服务器一直按 35 分钟前的旧锚点推「该起身走走了」
            //   17:13:38 才收到 manual reset（而这时手表早就开了几轮）
            //
            // restart 是"这一轮结束了"的唯一表达，丢了它 =
            // 服务器永远不知道你已经走满，会一直催下去。
            // 所以 RESTART 失败也必须进补发队列，和 PLAN 同等对待。
            if !ok, tag.hasPrefix("PLAN") || tag.hasPrefix("RESTART"), let payload = retryPayload {
                UserDefaults.standard.set(payload, forKey: Self.pendingKey)
            } else if ok, tag.hasPrefix("PLAN") || tag.hasPrefix("RESTART") {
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
