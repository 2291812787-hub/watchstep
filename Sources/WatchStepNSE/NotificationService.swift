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

        /// 「真收到推送」的时刻。主 App 用这个键判断推送这条路是不是真的在投
        /// （见 NudgePush.pushAlive）。每次投递都写 —— 这是唯一的 liveness 证据：
        /// POST 成功只说明我们发得出去，说明不了服务器真在推、APNs 真送到了。
        static let pushKey = "ws.lastPushAt"
        static func notePush(_ d: Date) {
            defaults.set(d, forKey: pushKey)
            // 顺手把「服务器是不是在投」的判断拉快一步：主 App 醒来时若发现
            // 已经很久没收到推送，会自己改排兜底链。
        }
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

        // 0) 先记一笔「推送到货了」。这是唯一能证明推送这条路真的在用的证据：
        //    POST 成功只说明 App 发得出去，说明不了服务器真在推、APNs 真送到了。
        //    主 App 靠它决定「只留看门狗」还是「排满 62 条兜底」。
        Local.notePush(Date())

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

        // 起算点：**以 payload 为准**，只在 payload 缺失时才用自己记的。
        let payloadAnchor = anchorEpoch > 0 ? Date(timeIntervalSince1970: anchorEpoch) : now
        //
        // 2026-12-11 改。原来是 `max(payloadAnchor, Local.anchor)` —— 取较晚的那个，
        // 于是扩展自己记的那条（它判定走够时写的）会盖过服务器发来的锚点。
        // 结果就是两条时间轴：主 App 已经开了新一轮（界面「已坐 6 分钟」），
        // 服务器还在按旧锚点推，而扩展用自己那条算出一个"对但来源不明"的分钟数。
        // 数字看着对，节奏全错 —— 用户的原话就是「数字是准的，但催得莫名其妙」。
        //
        // 现在：服务器发来的 anchor 就是唯一真相（它由主 App 每轮 sync 上报）。
        // `SharedState.anchor` / `Local.anchor` 只在 payload 里没有 anchor 时兜底。
        //
        // SHARED_STATE（2026-12-20）：优先读 App Group 里的共享锚点 ——
        // 那是主 App 刚写进去的**当前真相**，比 payload 里那条（可能几分钟前
        // 就发出来了）更准。payload 锚点只在共享域为空时使用。
        //
        // 为什么不能反过来（payload 优先）：服务器 3 分钟才推一条，
        // 中途你走满了、主 App 开了新一轮并写了共享锚点，扩展却还拿 payload
        // 那条旧锚点算 → 说"已满"或"还差 X 步"，和主界面对不上。
        // 用户反馈的"错节"就是这个。
        let sharedAnchor = SharedState.anchor
        let anchor: Date

        // STALE_PUSH_DROP（2026-12-21）
        //
        // 用户在 30 分钟刚结束、新一轮才 1 分钟时收到一条
        // 「本轮还差 150 步（0/150）· 已坐 1 分钟」—— 明显不该催。
        //
        // 日志铁证：
        //   14:37:09  服务器按旧锚点推 tick=42（它以为这轮过了 42 分钟）
        //   14:37:38  手表才把新锚点报上去（晚了 29 秒）
        // 这条推送是按旧锚点排的，到达时新一轮已经开始，它**已经作废**。
        //
        // 光换锚点重算正文不够：会算出"0/150 已坐 1 分钟"，那是新一轮的起始状态，
        // 拿出来催人毫无意义，而且和服务器记录的 42 分钟打架。
        // 所以：payload 锚点和共享锚点差得明显时，直接不显示这条。
        // 宁可少一条（下一轮还有），也不能在刚走完时说"你还差 150 步"。
        let mismatchLimit: TimeInterval = 90    // 超过 90 秒就算不同轮
        if let sa = sharedAnchor, anchorEpoch > 0,
           abs(sa.timeIntervalSince(payloadAnchor)) > mismatchLimit {
            Self.ping("NSE_STALE_PUSH", extra: [
                "payloadAge": Int(now.timeIntervalSince(payloadAnchor)),
                "sharedAge": Int(now.timeIntervalSince(sa)),
                "diff": Int(abs(sa.timeIntervalSince(payloadAnchor))),
            ])
            finish()          // 直接吞掉，不呈现任何通知
            return
        }

        // ★★ NSE_NEWER_ROUND_DROP + KICKOFF_REARM（2026-12-27）★★
        //
        // 用户实测：刚走满 150 步，紧接着就弹出「该起身走走了」，
        // 点进主界面却是「还剩 30 分钟 · 0/150」。
        //
        // 97 版的自检日志直接看到现场：
        //   11:26:32  sync sent/arg/ui 全是同一个锚点（新一轮刚起）
        //   11:26     服务器那条催促到达 —— 它是按**旧锚点**排的，在路上飞着
        //
        // 上面的 STALE_PUSH_DROP 本该拦住它，但阈值是 90 秒：
        // 新旧锚点只差 14 秒时**没拦住**，于是"刚走满就催"照旧发生。
        //
        // 这里补一条更直接的判据：**只要共享锚点比 payload 锚点新，
        // 就说明新一轮已经开始，这条推送天生作废。**
        // 差多少都是一样 —— 推送是按旧锚点算的，别人已经翻篇了。
        if let sa = sharedAnchor, anchorEpoch > 0,
           sa.timeIntervalSince(payloadAnchor) > 5 {     // 5 秒容忍时钟抖动
            let newerBy = Int(sa.timeIntervalSince(payloadAnchor))
            Self.ping("NSE_NEWER_ROUND", extra: [
                "payloadAt": Int(payloadAnchor.timeIntervalSince1970),
                "sharedAt": Int(sa.timeIntervalSince1970),
                "newerBy": newerBy,
            ])
            // ★★ KICKOFF_REARM（2026-12-27 新增）★★
            //
            // 原来这里只是 `finish()` 一走了之。用户现场（12-27 19:53）：
            //   · 服务器按旧锚点推 → 被这里吞掉 → **这一轮 30 分钟内一条都不响**
            //   · 本地 kickoff 也没排到「新锚点 + 窗口」，于是没人把下一轮叫起来
            //   · 用户点进 App 才用新锚点判定 → 「点进去就重置 30 分钟」
            //
            // 吞掉是对的（这条催的是上一轮），但**不能白吞**：
            // 我们此刻正好知道新一轮是从什么时候开始的，要把本地的「新一轮启动」
            // 通知重新排到 `共享锚点 + 窗口`，让这一轮能自己往下走。
            //
            // 只重排 kickoff，不呈现任何内容 —— 用户不该看到一条催上一轮的通知。
            Self.rearmKickoff(from: sa, target: target, windowMinutes: windowMin)
            finish()
            return
        }

        if let sa = sharedAnchor {
            anchor = sa
        } else if anchorEpoch > 0 {
            anchor = payloadAnchor
        } else {
            anchor = Local.anchor ?? now
        }

        // 区间起点。
        //
        // ANCHOR_NO_CLAMP（2026-12-18）：以前是 `max(anchor, now - window)` ——
        // 锚点一过期，起点就被悄悄拉到"最近 30 分钟"，于是**上一轮的步数被算进
        // 新一轮**：用户坐着没动，也能凑够 150 步 → 冒一条"走满了"；
        // 写完 Local.anchor 后又按新的 30 分钟窗口算 → 隔一会儿再冒一条。
        // 用户看到的就是"走满了反反复复"。
        //
        // 宁可"读不到就不判"（下面的闸门会拦），也绝不伪造一个更晚的起点。
        // 锚点过期时查询区间会很长，但闸门会用 age 判出来并拒绝判走够。
        let window = TimeInterval(windowMin * 60)
        let from = anchor

        pedometer.queryPedometerData(from: from, to: now) { data, err in
            let steps = data?.numberOfSteps.intValue ?? 0
            let remaining = max(0, target - steps)
            // 埋点：这一步是「扩展到底有没有被叫起来、能不能读到步数」的唯一证据。
            // 2026-12-10 之前扩展只报 NSE_DROP / NSE_RESTART，而且 /diag 没有 GET，
            // 所以「为什么还双响」「为什么 4.28 哑了」永远查不到。
            // err.code 105 = 运动授权没给（步数恒 0 的根）。
            Self.ping("NSE_FIRED", extra: [
                "steps": steps,
                "target": target,
                "remain": remaining,
                "anchorAge": Int(now.timeIntervalSince(anchor)),
                "err": (err as NSError?)?.code ?? 0,
            ])

            // payload 里设备 token 的键叫 dev（服务端 makePayload 就是这么写的）。
            // 以前这里取 info["token"] —— 永远是 nil，于是 guard 直接返回，
            // restart 一次都没发出去过。这是死循环的另一半原因。
            let token = (info["dev"] as? String) ?? (info["token"] as? String)

            // ── 合理性闸门 v2（2026-12-18）──────────────────────────────
            //
            // 用户实测（持续多天）：
            //   · 没走满却冒出来「走满了」
            //   · 刚冒一条「走满了」，隔一会儿又冒一条
            //   · 「已坐 XX 分钟」的数字一直很大，步数却恒为 0
            //
            // 根因有两层：
            // ① `from = max(anchor, now - window)` —— 锚点过期时，区间被悄悄
            //    拉成"最近 30 分钟"，把上一轮的步数全算进来。
            // ② 原闸门 `maxPlausible = age * 4.5 + 30` **只跟 age 有关**：
            //    坐 35 分钟算出来能走 9480 步，于是"150 步"根本不觉得可疑，
            //    而真正可疑的恰恰是"这一轮才开始几分钟就满 150 步"。
            //
            // 新闸门按**"这一轮才开始多久"**判，但要允许"盯住主界面快走"这种真实场景：
            // 用户明确说过「我有时候会直接看着主页面走 150 步让它尽快完成」——
            // 150 步以正常快走速度（约 2 步/秒）一分钟就能走完，全程小跑更快。
            // 所以上限取 2.5 步/秒 + 60 步余量：
            //   1 分钟 → 210，走满 150 完全放行
            //   3 分钟 → 510，正常走路也放行
            //   15 秒 → 97，此时"已走满 150"必是跨轮脏数据，拦住
            // 真正要拦的只有一种：**这一轮才十几十秒，却报满了 150 步**。
            let age = now.timeIntervalSince(anchor)
            let maxPlausible = Int(age * 2.5) + 60
            // 第二道：锚点本身过期（比一个窗口还久）时，这个区间跨轮的
            // 可能性极高 —— 即使步数"看起来合理"也不能当走够。
            let anchorStale = age > window + 120
            let suspicious = steps >= target && (steps > maxPlausible || anchorStale)
            if suspicious {
                Self.ping("NSE_IMPLAUSIBLE", extra: [
                    "steps": steps, "age": Int(age), "cap": maxPlausible,
                    "anchorAge": Int(age),
                ])
            }
            if steps >= target && !suspicious {
                content.title = "走够了"
                content.body = "本轮完成 ✓ 已走够 \(target) 步，重新计时。"

                // 先把自己这笔账记死 —— 这一步是同步的，一定会落盘。
                // 之后哪怕 restart 请求没送出去，下一轮也从这里算。
                Local.setAnchor(now)
                // SHARED_STATE：同时写进 App Group，主 App 立刻就能看到
                // 「这一轮已经在 now 结束」，不会再用旧锚点重复判定/重复重置。
                SharedState.startNewRound(anchor: now)

                // 再让服务端跟着前进。必须等请求真的发完才交出 contentHandler，
                // 否则系统立刻回收扩展，这个请求就死在半路（上一版的全部问题）。
                Self.notifyRestart(token: token, anchor: now)
            } else {
                content.title = "该起身走走了"
                let sitting = max(1, Int(now.timeIntervalSince(anchor) / 60))
                // 可疑数据时不要把那个离谱的数字写进正文（用户会以为真的走了那么多）
                let shown = suspicious ? 0 : steps
                let shownRemain = suspicious ? target : remaining
                content.body = "本轮还差 \(shownRemain) 步（\(shown)/\(target)）· 已坐 \(sitting) 分钟"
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

    /// 撤掉本地链里**这一轮剩下的所有槽位**（不只是同刻那一条）。
    ///
    /// 窗口 `[now - 20, now + grace + 20]`：
    /// 本地那条排在网格点 + grace，所以它落在窗口上界内；
    /// 下界留 20 秒容忍推送本身的网络抖动（推送到得比网格点晚一点）。
    ///
    /// 2026-12-10：窗口本来是 `[now-20, now+grace+20]`，只覆盖「本次这一条」。
    /// 只要推送晚到一会儿、或者 fireAt 因为 25 秒最小间隔被压缩过，窗口就算不中，
    /// 本地那条 40 秒后自己弹 → 用户每条提醒看到两份。
    /// 现在扩到「从现在起一整个 tick 长度」：推送到了，这一轮后面所有本地槽位
    /// 都退出，交给推送 —— 推送那边扩展会现查真实步数，本来就是更准的那条。
    /// 订阅者还在：主 App 每轮 tick 排链时若发现推送在，本来就只留看门狗，
    /// 所以这里撤掉的多余槽位不会造成「哑掉」。
    private static func dropLocalChain(around now: Date, grace: Double,
                                      completion: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let lower = now.addingTimeInterval(-20)
            // 上界 = grace（本地那条的推迟） + 一个 tick 的长度 + 20 秒抖动。
            // tick 从 payload 里拿不到长度，用 5 分钟保守取值 —— 它只影响
            // 「多撤几条」，撤多了也只是把这一轮让给推送，不会造成静默：
            // 下一轮推送照常来，而且 App 一醒就会重排。
            let upper = now.addingTimeInterval(grace + 20 + 300)

            var doomed: [String] = []
            var watchdog = 0
            for r in requests where r.identifier.hasPrefix("ws.nudge.c") {
                guard let fireAt = r.nextFireDate else { continue }
                if fireAt >= lower && fireAt <= upper {
                    doomed.append(r.identifier)
                    if fireAt.timeIntervalSince(now) > grace + 30 { watchdog += 1 }
                }
            }

            guard !doomed.isEmpty else { completion(); return }
            center.removePendingNotificationRequests(withIdentifiers: doomed)

            // 诊断：撤了几条、其中几条是远处的（看门狗）—— 判断窗口有没有真的命中
            Self.ping("NSE_DROP", extra: ["n": doomed.count, "far": watchdog, "grace": Int(grace)])
            completion()
        }
    }

    // MARK: - 新一轮的「启动」通知重排

    /// 让本地的「新一轮启动」通知跟着**共享锚点**走。
    ///
    /// KICKOFF_REARM（2026-12-27）：只在「这条推送是上一轮的、被吞掉」时调用。
    /// 那时我们是唯一知道新一轮从哪开始的人 —— 不在这里补一刀，
    /// 这一轮就会彻底没人叫醒（30 分钟内一条通知都没有）。
    ///
    /// 与主 App 的 `NotificationPlanner.scheduleKickoff` 用**同一个 id**，
    /// 所以两边谁先排谁赢，系统里永远只有一条，不会堆积。
    ///
    /// - Parameters:
    ///   - anchor: 新一轮的起点（共享锚点，手表亲口说过的事实）
    ///   - target: 目标步数
    ///   - windowMinutes: 一轮多长（payload 的 `window`），决定排到哪一刻
    private static func rearmKickoff(from anchor: Date, target: Int, windowMinutes: Int) {
        let window = TimeInterval(max(1, windowMinutes) * 60)
        let fireAt = anchor.addingTimeInterval(window)
        guard fireAt.timeIntervalSinceNow > 5 else {
            // 新一轮都已经过期了，补一条"马上就响"就是骚扰。
            Self.ping("NSE_REARM_SKIP", extra: [
                "anchorAge": Int(Date().timeIntervalSince(anchor)),
            ])
            return
        }

        let center = UNUserNotificationCenter.current()
        // 先取消旧的那条：它可能是按**上一轮**的锚点排的，留着就是一次错误的叫醒。
        center.removePendingNotificationRequests(withIdentifiers: [kickoffID])

        let content = UNMutableNotificationContent()
        content.title = "该起身走走了"
        content.body = "新一轮开始，目标 \(target) 步"
        content.sound = .default        // 有声音才有震动（watchOS 行为）

        var comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                                    from: fireAt)
        comps.timeZone = TimeZone.current
        center.add(UNNotificationRequest(
            identifier: kickoffID,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        )) { err in
            Self.ping("NSE_REARM", extra: [
                "fireIn": Int(fireAt.timeIntervalSinceNow),
                "err": err == nil ? 0 : 1,
            ])
        }
    }

    /// 主 App 的 kickoff id。两边必须一致 —— 否则系统里会存在两条。
    private static let kickoffID = "ws.kickoff"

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
