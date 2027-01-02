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
        // ★★ WINDOW_UNIT（2026-12-30）★★
        //
        // payload 里的 `window` 是**秒**（1800 = 30 分钟），不是分钟。
        // 这个变量以前叫 windowMin，但取的却是秒 —— 名字错了，害我算错一次：
        // 我在 rearmKickoff 里传了 `windowMinutes: windowMin`（1800），
        // 它内部再 ×60 → 108000 秒 = 30 小时，于是 GATE 的判据
        // `age < window` 永远成立，**每一条推送都被放行**。
        // 现场：NSE_GATED window=108000 age=2526 → 全放行，用户看到「全是起来走走」。
        let windowSec = TimeInterval(max(1, (info["window"] as? Int) ?? 1800))
        let windowMin = max(1, Int(windowSec / 60))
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

        // ★★ NEWER_ROUND_DROP（2026-12-26）★★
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
            Self.ping("NSE_NEWER_ROUND", extra: [
                "payloadAt": Int(payloadAnchor.timeIntervalSince1970),
                "sharedAt": Int(sa.timeIntervalSince1970),
                "newerBy": Int(sa.timeIntervalSince(payloadAnchor)),
            ])
            finish()          // 吞掉：新一轮已经开始，这条催的是上一轮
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
        // ★★ QUERY_CAP_V2（2026-12-31）★★
        //
        // 原版（12-28）把查询起点卡在"最多回看 window + 5 分钟"，
        // 目的是防止锚点过期几小时时把整天步数算进这一轮（1115 步那次）。
        // 但它引入了新的错配（12-30 22:21 用户实拍）：
        //   主界面 +51:41 · 34/150 步
        //   通知   已坐 35 分钟 · 21/150 步
        // 同一个时刻，界面和通知各显示一个数字 —— 因为界面用真实锚点，
        // 通知用被砍到 35 分钟前的起点。**用户看到的是两个真相。**
        //
        // 现在改成：**不再砍步数区间**，起点永远是真实锚点。
        // 锚点过期这件事由"走够判定"负责（见下面 NO_SATISFIED_OVER_WINDOW）：
        // 区间太长时读到的步数不可信，那就**判不了走够**，但步数照实显示。
        //
        // 宁可显示"你这一轮走了 1115 步"（数字偏大），
        // 也不要让界面和通知各自说一个不同的数。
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

            // NSE_SYNC：这次唤醒本身就证明"手表还在"，顺手把真实锚点报上去。
            // 这是服务器唯一可靠的同步通道 —— 主 App 在后台几乎不会被给到 tick。
            // ★★ HEARTBEAT_USE_SHARED（2027-01-02）★★
            //
            // 这里原来发的是 `anchor` —— 但那个变量早被上面的逻辑换成了
            // **服务器 payload 里的旧锚点**。于是心跳变成了：
            //   手表把服务器自己的旧值报回去 → 服务器认为"没变化" → 继续按旧账推。
            //
            // 现场（01-02 19:12）：
            //   heartbeat anchor 11:12:56 -> 10:39:48 (diff -1988s)
            // 箭头后面才是服务器采纳的值，而它恰恰是旧值 —— 方向是反的。
            //
            // 心跳必须报 `sharedAnchor`（App Group 里手表自己写的那个），
            // 那才是"这一轮从几点开始"的真实事实。
            Self.syncAnchor(token: token, anchor: sharedAnchor ?? anchor,
                            target: target, windowSec: window)

            // ★★ SILENT_PING（2027-01-01）★★
            //
            // 服务器发现锚点太旧时不再发催促，改发 silent:1 的唤醒包。
            // 这一条的唯一目的就是叫醒我们、把真实锚点报上去（上面那行 syncAnchor）。
            //
            // 报完之后：**如果按手表自己的锚点确实该催了，就由我们发一条**，
            // 不依赖服务器的节奏。否则直接交回，不呈现任何内容。
            //
            // 注意这里仍然无法"阻止"呈现 —— 所以必须在下面把 content 改掉，
            // 让最坏情况下也不会弹出一条催旧账的消息。
            let silentPing = (info["silent"] as? Int) ?? 0
            if silentPing == 1 {
                let myAge = now.timeIntervalSince(anchor)
                if myAge < window {
                    // 还没到点：不呈现。交回一份空内容（系统会当成空通知处理，
                    // 手表上不会出现"该起身走走了"）。
                    content.title = "已同步"
                    content.body = "本轮 \(steps)/\(target) 步"
                    self.bestAttempt = content
                    Self.ping("NSE_SILENT_SYNC", extra: [
                        "age": Int(myAge), "steps": steps,
                    ])
                    finish()
                    return
                }
                // 到了该催的点：按手表自己的锚点发一条正确的
                Self.ping("NSE_SILENT_FIRE", extra: [
                    "age": Int(myAge), "steps": steps,
                ])
                content.title = "该起身走走了"
                content.body = "本轮还差 \(max(0, target - steps)) 步（\(steps)/\(target)）· 已坐 \(max(1, Int(myAge / 60))) 分钟"
                self.bestAttempt = content
                finish()
                return
            }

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
            // ★★ CAP_FIXED（2026-12-31）★★
            //
            // 原来 maxPlausible 随 age 线性放大（age*2.5+60）：
            //   age=15s  → 97    （"走满150"必是脏数据，拦）
            //   age=1h   → 9060  （9000 步都算合理 → 等于不拦）
            // 这让"锚点过期"这条本来就该拦的情况，反而被年龄撑开了门。
            //
            // 改成固定上限：一轮里步数不会超过 2.5 步/秒 × 最长窗口。
            // 上限 = max(300, 2.5 × min(age, window))，也就是封顶在窗口长度，
            // 绝不因为锚点更老就放宽。
            // 封顶 600：一轮 30 分钟里，正常快走最多也就 400~500 步。
            // 超过 600 还称"这一轮"的，只会是区间跨了轮。
            // 而真实用户"走满 150 步"永远远低于 600，不会误伤。
            let maxPlausible = 600
            // ★★ SATISFIED_IS_SATISFIED（2026-12-31）★★
            //
            // 用户实拍（12-31 17:20）：
            //   NSE_FIRED        steps=291 remain=0   ← 他真的走满了
            //   NSE_IMPLAUSIBLE  steps=291 cap=600 age=3241  ← 被判可疑
            //   → 一条「走够了」都没弹出去；同一时刻服务器还在发「该起身走走了」
            //
            // 罪魁是这行 `anchorStale = age > window + 120`：
            // 锚点老了（54 分钟 > 32 分钟）就判「可疑」，把**真实的走满**也拦掉。
            //
            // 锚点旧只说明"这一轮拖得久"（App 挂起、同步没到、服务器没跟），
            // **不说明步数是假的**。291 步完全正常，没有任何可疑之处。
            //
            // 走满的唯一判据是 steps >= target。唯一还能称可疑的是
            // 「步数大到一轮里不可能出现」—— 那个由 maxPlausible 负责。
            // 锚点新旧不该参与这个判断。
            let suspicious = steps >= target && steps > maxPlausible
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
                // ★★ GATE_IN_EXTENSION（2026-12-30）★★
                //
                // 用户实拍（12-30 11:00）：
                //   主界面：正常 · 还剩 7 分钟 · 4/150 步
                //   同时弹出的通知：「还差 150 步（0/150）· 已坐 21 分钟」
                //
                // 讽刺的是这两条说的是**同一轮**，只是按两个锚点各算一遍。
                // 用户的原话点破了本质：
                //   「问题是时间还没有到他要催的时间」
                //
                // 服务器**没有权利决定什么时候该催**。它的 nextAt 是按它内存里
                // 那个锚点算的，而那个锚点随时可能和手表差几十分钟
                // （App 挂起、同步延迟、历史假锚点）。锚点一错，它就开始按
                // 自己的节奏催，完全不管手表那边还剩 7 分钟。
                //
                // 而手表才是唯一知道"这一轮从几点开始"的地方。
                //
                // 所以：**服务器只负责把"你来看看"这个信号推过来（心跳），
                // 该不该真的弹，由扩展在此刻看一眼自己的锚点决定。**
                //
                // 这不是"吞掉推送"（那是 12-28 的错，会让整轮哑火）：
                // 信号照收，只是不给用户看。下一轮心跳照样会来。
                //
                // 判据只有一个：从**手表自己的锚点**到现在，够不够一个窗口。
                if age < window {
                    Self.ping("NSE_GATED", extra: [
                        "age": Int(age),
                        "window": Int(window),
                        "stay": Int(window - age),
                        "steps": steps,
                        "payloadAge": Int(now.timeIntervalSince(payloadAnchor)),
                    ])
                    // 还没到点 —— 这一条不呈现。把"下一轮启动"排到真正该催的时刻，
                    // 保证到点一定有人叫醒（不依赖服务器的节奏）。
                    // ★★ GATE_AS_TEXT（2026-12-30 修）★★
                    //
                    // 原方案是「不呈现」（直接 finish）。**行不通**：
                    // UNNotificationServiceExtension 无法阻止通知显示 ——
                    // 只要交回 contentHandler，系统就会弹，而我们交回的是
                    // 服务器写的占位正文（「本轮 150 步 · 到点提醒你起身」），
                    // 用户看到的是一张模板卡片，比不弹更糟（12-30 15:45 实拍）。
                    //
                    // 改成：不拦，但把正文换成此刻真实的数字。
                    // 一条内容正确的通知，远好过一张服务器模板。
                    // 真正「该不该响」的控制还是放回服务器：让它的节奏别乱跳。
                    Self.ping("NSE_EARLY_TEXT", extra: [
                        "age": Int(age),
                        "stay": Int(window - age),
                        "steps": steps,
                    ])
                    content.title = "还剩 \(max(1, Int((window - age) / 60))) 分钟"
                    content.body = "本轮 \(steps)/\(target) 步 · 还差 \(max(0, target - steps)) 步"
                    self.bestAttempt = content
                    finish()
                    return
                }

                content.title = "该起身走走了"
                // ★★ SITTING_VS_QUERY（2026-12-31）★★
                //
                // 用户实拍（12-30 22:21）：
                //   主界面：+51:41 · 34/150 步
                //   通知  ：还差 129 步（21/150）· **已坐 35 分钟**
                //
                // 「35」不是巧合 —— 我把 sitting 算成了 now - from，
                // 而 from 被 QUERY_CAP 卡在「最多回看 35 分钟」，
                // 于是**无论坐多久，永远显示 35**。
                //
                // 这是把两件不同的事塞进了一个变量：
                //   · 步数区间**必须**限制（否则把整天步数算进这一轮）
                //   · 已坐时长**绝不能**限制（它就是本轮的长度）
                //
                // 已坐 = 从**真实锚点**到现在。锚点过期就如实显示「已坐 51 分」——
                // 那正是用户要知道的；数字大不是 bug，是因为他真的坐了很久。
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

    /// 让本地的「新一轮启动」通知落在**手表自己的锚点**上。
    ///
    /// GATE_IN_EXTENSION（2026-12-30）：服务器现在只发心跳，由扩展决定弹不弹。
    /// 心跳被拦下的那一刻我们就欠一个"到点叫醒" —— 否则本轮到了时间也没人说话。
    /// 这里用 anchor + window 把 kickoff 排到该催的那一刻，幂等，重复调用无害。
    ///
    /// `ws.kickoff` 与主 App `NotificationPlanner.kickoffID` **必须是同一个 id**，
    /// 否则系统里会存在两条，到点双响。
    private static let kickoffID = "ws.kickoff"

    private static func rearmKickoff(from anchor: Date, target: Int, windowMinutes: Int) {
        let window = TimeInterval(max(1, windowMinutes) * 60)
        let fireAt = anchor.addingTimeInterval(window)
        guard fireAt.timeIntervalSinceNow > 5 else { return }

        let center = UNUserNotificationCenter.current()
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
        ), withCompletionHandler: nil)
    }

    // MARK: - 每次被唤醒都补报一次锚点

    /// ★★ NSE_SYNC（2026-12-31）★★
    ///
    /// 用户实拍（12-31 21:40）：「过了 26 分钟，就一开始提醒了一下，
    /// 接下来每隔 3 分钟都没提醒。」
    ///
    /// 服务器日志：`silent 锚点已 63 分钟 > 60 分钟，停推等手表上报`。
    /// 它停得没错 —— 手上那份锚点一小时没更新，拿它催人一定是错的。
    ///
    /// 但**手表根本不会主动上报**：watchOS 在后台几乎不给 tick，
    /// 主 App 的 `sync()` 自然跑不起来。这不是 bug，是平台限制。
    ///
    /// 而每次推送**一定会唤醒通知扩展**（NSE_FIRED 就是证据）。
    /// 所以这就是唯一稳定存在的同步通道：**扩展被唤醒时顺手报一次锚点**。
    ///
    /// 用 sync 而不是 restart：restart 的语义是「这一轮结束了」，
    /// 会被服务器当成新一轮；这里只是「我还在，现状是这样」。
    private static func syncAnchor(token: String?, anchor: Date, target: Int, windowSec: TimeInterval) {
        guard let token, !token.isEmpty,
              let url = URL(string: "https://watch.webchangming.top/nudge") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 5
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "ws": 1,
            "token": token,
            "heartbeat": 1,          // 明确标出：这只是心跳，不是新一轮
            "anchor": Int(anchor.timeIntervalSince1970),
            "target": target,
            "window": Int(windowSec),
            "tick": 180,
        ])

        final class Box: @unchecked Sendable { var status = -1 }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { _, resp, _ in
            box.status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 3.0)
        ping("NSE_SYNC", extra: ["status": box.status, "anchorAge": Int(Date().timeIntervalSince(anchor))])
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
