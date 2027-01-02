import Foundation
import WatchKit
import Combine
import WidgetKit

/// 引擎：把「状态 → 判定 → 动作 → 通知对账」串成一条链。
/// 所有入口（前台 tick、后台刷新、开机、用户点按钮）都调同一个 `tick`，
/// 不存在第二套逻辑。
final class WatchEngine: ObservableObject {
    static let shared = WatchEngine()

    /// 服务器推送是「精确数字」那一层，本地链是「服务器挂了」时的备胎。
    ///
    /// 4.28 把这里设成 true，等于关掉备胎，只留一条命。2026-12-09 改回来。
    /// 两条同时存在但不许同时可见：
    ///   1. 本地链每条往后推 `chainGrace` 秒，永远比推送晚一步；
    ///   2. 推送真到了，通知扩展在投递时把同刻还挂着的本地槽位撤掉；
    ///   3. 服务器没响应（`NudgePush.serverOK == false`）时，正常到点那一刻
    ///      由 App 自己 fireNow，不指望推送。
    /// 服务器死了 → 没人撤 → 本地那条按时响，只是正文是排程时的快照。
    static let remoteNudgeOnly = false

    /// 本地链相对网格点推迟多久。必须大于「APNs 推送 + 扩展改写」的正常耗时，
    /// 否则推送还没到、本地就先弹了，紧接着又来一条。
    static let chainGrace: TimeInterval = 40

    /// 服务器推送存活时，本地只留这一条「看门狗」，排在 now + 这么久之后。
    ///
    /// 为什么不再并行排 62 条：4.31 让本地链和服务器推送**同时**在跑，靠 NSE
    /// 在推送到达时按时间窗口撤掉同刻槽位。实测撤不掉 —— 每轮 tick 都会因为
    /// 槽位下标漂移、逾期丢弃、25 秒最小间隔压缩而重排，实际 fireAt 早就不在
    /// anchor+i*tick+grace 的网格上了，窗口算不中。结果用户每条提醒都看到两份。
    /// 那个方向的天花板就在这里，2026-12-10 改成下面这样。
    ///
    /// 现在的规矩：同一时刻系统里只允许存在一条「可能响」的本地通知。
    ///   · 推送在（POST 通 + 近期真收到过推送）→ 只有这条看门狗，每次 tick 都把它
    ///     往后滚，永远轮不到它响；任何一条推送到达时 NSE 也会顺手把它撤掉。
    ///   · 推送不在 → 立刻改排满 62 条，那时没有推送，不可能重复。
    /// 只有「推送停了」+「App 也冻住了」两个条件同时成立，看门狗才会响一次 ——
    /// 正好补上「服务器死了就全静默」这个洞。
    static let watchdogGap: TimeInterval = 12 * 60

    // MARK: - 对外状态

    @Published private(set) var config: Config
    @Published private(set) var stepsInWindow: Int = 0
    /// 上次让表盘重读的时间，和上次发布的锚点。
    /// 表盘刷新有预算，不能每轮 tick 都喊。
    private var lastWidgetReload = Date.distantPast
    private var lastPublishedAnchor: Date?
    /// 本次运行一共喊了表盘多少次、最后一次是几点。自检页直接摆出来。
    ///
    /// 这不是装饰：表盘不刷新的病因如果是「预算被我们自己撞满」，
    /// 那么唯一能证伪它的办法就是数出来「一小时到底喊了几次」。
    /// 之前所有争论都停留在猜，缺的就是这个数。
    private(set) var widgetReloadCount = 0
    private(set) var lastWidgetReloadAt: Date?
    @Published private(set) var lastDecision: Decision = .unknown
    @Published private(set) var lastCheckAt: Date?
    @Published private(set) var nudgesToday: Int = 0
    @Published private(set) var longestIdle: TimeInterval = 0
    @Published private(set) var pendingNotifications: Int = 0

    /// 自检页用：「现在到底是谁在投递」。
    ///
    /// 这是判断双响/哑掉的唯一入口，比任何日志都直接：
    ///   · 投递者 = 服务器 → 本地预排必须是 0
    ///   · 投递者 = 本地   → 服务器没有确认，预排应该 > 0
    /// 两边同时有东西，就是双响。
    var deliveryIsServer: Bool { NudgePush.shared.pushAlive(maxAge: 12 * 60) }

    var deliverySummary: String {
        let confirmed = NudgePush.shared.serverConfirmedText
        let who = deliveryIsServer ? "服务器" : "本地兜底"
        return "投递者：\(who)\n服务器确认：\(confirmed)\n预排：\(pendingNotifications) 条"
    }
    @Published private(set) var notificationAuth: String = "未询问"
    @Published private(set) var stepCountingAvailable: Bool = StepReader.shared.isAvailable
    @Published private(set) var lastError: String = ""
    /// 昨夜睡眠分钟数（服务器 /sleep，来自 iPhone 快捷指令推的 Health 数据）
    @Published private(set) var sleepMinutes: Int? = SharedSnapshot.load()?.sleepMin
    /// 手表自己读 HealthKit 的进度/结果（自检页显示，验收用）
    @Published private(set) var healthSleepStatus: String = HealthSleep.shared.statusLine()

    /// 此刻为什么没在催（充电/摘下/低电/时段外）。nil = 一切正常。
    @Published private(set) var quiet: QuietReason?
    /// 最近一次读到的环境，界面直接显示。
    @Published private(set) var surroundings: Surroundings = .unknown

    /// 自检结果（验收用）
    @Published private(set) var selfCheckLog: [String] = []

    private var timer: Timer?
    private var busy = false

    /// 后台两次判定之间的最小间隔（秒）。**只跟「多久看一次步数」有关，
    /// 与「催命间隔」config.tickMinutes 无关** —— 两者一度被混用，
    /// 导致把催命间隔调大后，走够 200 步要等同样久才播报。
    /// 30 秒是 3.5 的原始行为（前台），后台放慢到 60 秒：功耗减半，
    /// 最坏延迟 1 分钟，而不是 5 分钟、更不是 30 分钟。
    static let backgroundTickFloor: TimeInterval = 60

    /// 前台刷新间隔。
    ///
    /// 2026-12-18 用户反馈：**「以前一抬腕就是新步数，现在打开主界面走很多步，
    /// 界面上才动一点点，必须点刷新按钮才对」**。
    /// 原来这里是 30 秒 —— 人边走边看表，30 秒才动一次，观感就是"不刷新"。
    /// 前台本来就不该心疼那点电（屏幕亮着，耗电大头是屏幕不是计步器），
    /// 而且 StepReader 有缓存兜底，3 秒一次不会打爆数据库。
    static let foregroundTickFloor: TimeInterval = 1

    /// 催命期（坐满一个窗口还没走够）的读数间隔。
    ///
    /// 60 秒的旧值在「30 分钟 150 步」这个尺度上就是半个目标：用户走了 50 步，
    /// 通知里的数字还停在 0。催命期单独收紧到 20 秒 —— 只在真正需要提醒的
    /// 那段时间多花电，其余时间照旧。
    static let nudgeTickFloor: TimeInterval = 20

    /// 只有落在这么久以内的槽位才允许带精确数字。
    /// 更远的槽位写进去就冻结，等它弹出来时数字早就错了 —— 宁可不说数字。
    static let liveTextWindow: TimeInterval = 30 * 60

    /// 这一次读到的步数是什么时候读的。正文只有在这之后 75 秒内才敢写数字，
    /// 见 reconcileNotifications。
    private var stepsReadAt: Date?
    /// 冷启动会连打三次 boot/tick（didFinishLaunching、didBecomeActive、onAppear）。
    private var lastForceBootAt: Date?
    /// HealthKit 唤醒的防抖。它会因为历史样本同步也触发，不能来一次查一次。
    private var observerTickAt: Date?
    /// 冷启动三次 boot 的去重时刻。
    private var bootTickAt: Date?
    /// 上一次给服务器补发 start（闹钟保活）的时刻。防止每 tick 都发。
    private var lastAlarmKeepaliveAt: Date?
    /// 这一轮查询是什么时候发起的。用来解除卡死，见 tick()。
    private var busySince: Date?
    private var pendingForce = false
    private var booted = false

    /// SYNC_TRACE_V1：上一次写进 chainLog 的 sync 指纹。
    /// 用来避免前台每秒一次 tick 把日志刷满 —— 只有真正变化时才记。
    private var lastSyncSig: String = ""

    private init() {
        config = Config.load()
        nudgesToday = AnchorStore.shared.nudgesToday
        longestIdle = AnchorStore.shared.longestIdle
    }

    // MARK: - 生命周期

    /// APNs token 拿到了就转交给 NudgePush（它负责把「这一轮」报给服务器）。
    func setPushToken(_ hex: String) {
        NudgePush.shared.setToken(hex)
    }

    func boot() {
        guard !booted else {
            // 冷启动会连打三次 boot：didFinishLaunching、didBecomeActive、onAppear。
            // 每一次都 force tick，而 force 在 busy 时会排成 pendingForce 串行再跑一遍
            // —— 界面于是显示「0/150 → 第一轮 → 第二轮」，就是那个"好几轮延迟"。
            // 5 秒内的重复 boot 直接忽略：第一次已经把该查的都查了。
            if let t = bootTickAt, Date().timeIntervalSince(t) < 5 { return }
            tick(force: true)
            return
        }
        booted = true
        bootTickAt = Date()
        // 给延长会话装一盏独立的哨兵灯：它只认时钟，不认 tick 链路。
        // 见 ExtendedSessionManager.shouldRun 的注释 —— 这是「整夜耗电」的根。
        ExtendedSessionManager.shared.shouldRun = { [weak self] in
            guard let self = self else { return false }
            let cfg = self.config
            return cfg.enabled && cfg.isActive(at: Date())
        }
        // 进前台就把通知中心里已经弹过的清掉：该响的时候都响过了、也震过了，
        // 堆着只会变成「一打开一堆消息」。（待发的整条链绝不动 —— 那是后台继续催的命根。）
        NotificationPlanner.shared.clearDeliveredNotificationCenter()
        NotificationPlanner.shared.requestAuthorization()
        NotificationPlanner.shared.authorizationStatus { [weak self] s in
            self?.notificationAuth = s
        }
        startTicker()
        WatchBackgroundScheduler.shared.reschedule()

        // 装上「有新步数就叫醒我」这条通道。它是通知能不能准的关键，
        // 但要付费团队的 HealthKit 后台投递权限；没授权也不影响主流程，
        // 只是退回定时器轮询（那就还是会有几分钟的滞后）。
        HealthSteps.shared.requestAuthorization()
        HealthSteps.shared.startObserver()
        // 运动与健身：上传和通知扩展读的都是 CMPedometer，
        // 那是独立于 HealthKit 的另一套授权。之前一次都没申请过，
        // 所以界面有步数、上报和通知里永远是 0。
        StepReader.shared.requestAuthorization { [weak self] in
            let s = StepReader.shared.authorizationStatus
            NetLog.mark("Motion 授权=\(s)")
            if s == "authorized" { self?.tick(force: true) }
        }
        SleepSync.refresh { [weak self] m in
            guard let self, let m else { return }
            DispatchQueue.main.async { self.sleepMinutes = m }
        }
        // 手表自己去 HealthKit 读睡眠并上传 —— 手机不参与。
        // 进前台第一次必定真读（force），之后跟 tick 一起按 30 分钟节流。
        HealthSleep.shared.tick(force: true) { [weak self] s in
            DispatchQueue.main.async { self?.healthSleepStatus = s }
        }
        tick(force: true)
    }

    /// 自检页手动重读时把结果贴回来（HealthSleep 的回调在主线程之外）
    func setHealthSleepStatus(_ s: String) {
        healthSleepStatus = s
    }

    /// HealthKit 说有新步数样本了 —— 立刻重算一次。
    ///
    /// 这是整条「通知要准」链路上唯一的新东西。以前 App 只能靠 30 秒/60 秒的
    /// 定时器自己醒，watchOS 又只给约 4 次/小时的后台刷新，于是：
    /// 你走了 50 步，第 3 分钟那条通知还是「还差 150 步」—— 因为它是 t=0 写的，
    /// 中间没有任何人叫醒 App 去改。走满 150 步也不重启，同理。
    ///
    /// 现在改成系统一有新的步数样本就叫醒我们（HealthSteps + .immediate），
    /// 醒来第一件事就是重读步数、重写整条通知链。
    ///
    /// 防抖：HealthKit 会因为在同步历史样本也触发，不能来一次查一次。
    ///
    /// LIVE_STEPS_V1（2026-12-20）：原来是 **15 秒**。
    /// 用户实测「快走时看主界面，走一步数不动一下，点刷新直接跳几十步」——
    /// 15 秒的防抖对快走来说就是一百多步的滞后（每秒 7 步 × 15 秒）。
    /// 慢走只差几步，快走差几十步，误差和步速成正比，正是节流窗口造成的。
    ///
    /// 现在：前台 0.5 秒，后台 15 秒。
    /// 前台的重复查询由 StepReader 的缓存挡住（0.8 秒），不会打爆数据库；
    /// 后台保持 15 秒，避免系统频繁唤醒我们耗电。
    func stepSamplesArrived() {
        let now = Date()
        let gap: TimeInterval = isBackgroundNow() ? 15 : 0.5
        if let t = observerTickAt, now.timeIntervalSince(t) < gap { return }
        observerTickAt = now
        StepReader.shared.invalidateCache()
        tick(force: false)
    }

    /// 前台定时器：每 3 秒看一眼（前台），后台交给 backgroundTickFloor 兜住。
    /// 2026-12-18 从固定 30 秒改成按前后台分开 —— 30 秒对"边走边看"太慢，
    /// 用户看到的就是"走了半天界面不动，点刷新才对"。
    private func startTicker() {
        timer?.invalidate()
        let t = Timer(timeInterval: Self.foregroundTickFloor, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // 后台时不 force，让 tick 内部那 60 秒节流生效，省电
            self.tick(force: false)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 现在是不是在后台。仅用于留痕，不参与任何判定 —— 判定答错一次就会
    /// 静默一整天，所以宁可判定只看时间，视角只用来记账。
    private func isBackgroundNow() -> Bool {
        // FRONT_FIX_V1（2026-12-20）
        //
        // 原来写的是 `applicationState != .active` —— **把 .inactive 也算成后台了**。
        // 而 watchOS 上「手腕放下但 App 还在屏幕上」就是 .inactive，
        // 抬手的一瞬间也常常先是 .inactive 再变 .active。
        // 后果：用户盯着主界面看，却被当成后台，走 60 秒节流 ——
        // 步数半天不动，点一下刷新才跳（用户 2026-12-20 实测：108 → 112）。
        //
        // 只有真正退到后台（.background）才算后台。
        return WKExtension.shared().applicationState == .background
    }

    // MARK: - 主循环

    /// 通知在**前台**被系统呈现时补记一笔。
    ///
    /// 系统的既定行为：窗口在前台时呈现的通知**不会进入通知中心的「已投递」列表**，
    /// 所以 NotificationPlanner.consumeDelivered 永远看不见它，lastNudgeAt 就不会更新。
    /// 引擎于是以为「这一轮还没催过」，几十秒后自己又发一条 ——
    /// 用户看到的就是「还差 100 步」过了几秒变成「还差 50 步」。
    ///
    /// 后台的通知会正常进通知中心，走 consumeDelivered 那条路即可；
    /// 这里补的是前台这一条盲区。
    func notePresented(_ identifier: String) {
        let now = Date()
        let last = AnchorStore.shared.lastNudgeAt
        // 只往前记，不往回拨：同一条通知可能触发多次回调。
        if last == nil || now.timeIntervalSince(last!) >= 0.5 {
            AnchorStore.shared.lastNudgeAt = now
        }
    }

    func tick(force: Bool) {
        // ---- 步数上报：先于一切判断 ----
        //
        // 上报是**数据**，不是提醒。它只跟时钟有关：到了整点该报就报。
        // 以前这行排在「后台节流」和「时段外早退」后面，后果是：
        // 夜里 23:30 那个点正好落在时段外、或恰被限流跳过，那一条就永远不报 ——
        // 服务器上看起来像「App 死了」，其实是自己把数据口关上了。
        // tickIfNeeded 自带「每个时点只发一次」的判据，多调几次是免费的。
        StepsUploader.shared.tickIfNeeded(now: Date())

        // 睡眠也一样：到点自己读 HealthKit 自己传。自带 30 分钟节流，
        // 失败不排队 —— 数据在 HealthKit 里，下一轮重读重发。
        HealthSleep.shared.tick(force: false) { [weak self] s in
            DispatchQueue.main.async { self?.healthSleepStatus = s }
        }

        // ---- 后台节流 ----
        //
        // 扩展会话让 App 在屏幕熄灭后仍然活着，于是那个 30 秒的 Timer 也一直在跑：
        // 每 30 秒查一次 CMPedometer（唤醒计步协处理器）+ 重排一遍通知链。
        // 这是待机耗电的主要来源 —— 1–2%/小时，睡一觉就是十几个点，而夜里
        // 用户根本不在走路，这些查询的答案永远是 0。
        //
        // 后台状态下按固定 60 秒限流，功耗砍一半；
        // 前台和 force（会话启动、回到前台、后台任务唤醒）不受影响。
        //
        // **绝不能拿 config.tick 当这个阈值**（原来就是，是我的错）：
        // config.tick 是「催命间隔」，默认 5 分钟、设置里能调到 30 分钟。
        // 用它当节流阀，等于「你把催命间隔设成 30 分钟，走够 200 步后
        // 要等 30 分钟才告诉你」—— 两件毫不相干的事被绑成了一根绳。
        // 走够与否是事实，跟多久催一次毫无关系。
        if !force, isBackgroundNow(),
           let last = AnchorStore.shared.lastTickAt,
           Date().timeIntervalSince(last) < Self.backgroundTickFloor {
            return
        }

        // ---- 时段外：一步都不做 ----
        //
        // 0 点到 8 点本来就不该有任何判定：走没走够、差多少步，夜里都没有意义。
        // 而每查一次 CMPedometer 都要唤醒计步协处理器，这是实打实的电。
        // 这里只顺手把延长会话收回去，然后就返回。
        // force（用户点进来 / 会话启动 / 后台任务）除外 —— 那时要显示真实状态。
        if !force {
            let cfgNow = config
            if !cfgNow.enabled || !cfgNow.isActive(at: Date()) {
                ExtendedSessionManager.shared.setDesired(false)
                return
            }
        }

        if busy {
            // 卡死保护：CMPedometer 的回调有可能永远不来 —— 在「App 正要被系统
            // 冻结」的那一瞬间发起查询就是这样：进程冻住，回调排不上，解冻后
            // 也可能已经丢了。不解除的话 busy 永真，之后每一次 tick 都被这里
            // 直接丢弃：界面不动、通知也不再重排，用户「点开才发现弹窗根本没弹」。
            if let since = busySince, Date().timeIntervalSince(since) > 10 {
                busy = false
                busySince = nil
                pendingForce = false
            } else {
                // 已经在查了。force 的那次不能悄悄丢掉 —— 用户点进来这一刻的答案必须
                // 是准的，所以记一笔，等这一轮回来再补跑一次（串行，不并发）。
                // 以前 force 会直接并行进来，两次查询的回调互相覆盖 stepsInWindow，
                // 于是同一秒里先得 195 再得 200 —— 这也是"两条通知先后到"的帮凶。
                if force { pendingForce = true }
                return
            }
        }
        busy = true
        busySince = Date()
        reloadConfig()

        let now = Date()

        // 每次 tick 都续一次后台唤醒。
        //
        // 以前只在 boot() 和「后台任务完成」时排。那一次若被系统直接丢掉
        // （watchOS 只给大约 4 次/小时，还会静默吞掉），后面就再没有第二个人
        // 去排 —— App 从此彻底睡死，直到用户主动点进来。充电过程中的整段
        // 「盲区」就是它造成的。
        // reschedule() 内部有 60 秒节流，重复调用是免费的。
        WatchBackgroundScheduler.shared.reschedule()

        // 留痕：后台到底有没有在跑。这是唯一能证伪"死在后台"的依据，
        // 自检页会把这两个数摆出来。
        //
        // **必须在 saneAnchor 之后写**：saneAnchor 的「断了 6 小时」判据读的就是
        // 这个键，先写等于把它自己刚数好的证据擦掉 —— 那个分支从来没生效过。
        AnchorStore.shared.tickCount += 1
        if isBackgroundNow() {
            AnchorStore.shared.lastBgTickAt = now
            AnchorStore.shared.bgTickCount += 1
        }
        let cfg = config
        let anchor = saneAnchor(now: now, cfg: cfg)
        AnchorStore.shared.lastTickAt = now

        // 把上次没送到的动作补发掉。
        //
        // 走满那一刻如果断网，「这一轮结束/开始」就丢了，服务器会一直催下去
        // （12-31 用户实拍过两次）。这里是唯一的补偿点 —— 以前写了 flushPending
        // 却没人调用，等于没有补发机制。
        NudgePush.shared.flushPending()

        // force 的语义就是「现在到底怎样」：用户点进来、回到前台、后台任务醒来、
        // 常驻会话启动。这种时刻绝不能拿缓存回答 —— 刚走够 200 步点进来却读到
        // 走够前的旧账，就会先发一条"起来走动"、再发一条"已满 200 步"。
        if force { StepReader.shared.invalidateCache() }

        // 步数上报已在 tick 开头处理（那儿不受限流/时段影响）。

        // 本轮累计：从本轮起点（anchor）到现在走了多少，只增不减。
        //
        // 以前用「最近一个窗口」的滑动口径，窗口一往前滑，早期的步数就掉出去，
        // 于是提醒会倒车：先说差 21 步，走几步过了 3 分钟反而说差 50 步。
        // 累计口径不会倒车；代价是锚点必须可靠推进，否则区间无限拉长。
        // 现在 apply() 里一达标就 AnchorStore.reset(to: now)，所以上限就是一轮。
        let windowStart = RuleEngine.stepQueryStart(anchor: anchor, now: now, config: cfg)
        StepReader.shared.steps(from: windowStart, to: now) { [weak self] steps in
            guard let self = self else { return }
            self.apply(steps: steps, anchor: anchor, now: now, cfg: cfg)
            // 走满时 apply() 会把锚点重置成「现在」——新一轮从零开始计时。
            // 但传进 reconcile 的 steps 还是刚才那个 ≥200 的旧值、anchor 还是旧值，
            // 于是 reconcile 命中「已走够 → 一条都不留」，把新一轮的通知全撤了。
            // 之后要等下一次 tick 才补排；而用户不点进来，下一次 tick 永远不来 ——
            // 这就是「5 分钟走满后，不点进去就不再提醒，卡在那里」的全部原因。
            //
            // 所以这里必须用**重置后**的锚点和归零的步数去重排：走满的同一瞬间
            // 就把下一轮该催的那条排进系统，App 之后死不死都挡不住它响。
            let liveAnchor = AnchorStore.shared.anchor
            let liveSteps = liveAnchor > anchor ? 0 : steps
            self.reconcileNotifications(steps: liveSteps, anchor: liveAnchor, now: Date(), cfg: cfg)
            self.publishSnapshot(liveAnchor: liveAnchor, liveSteps: liveSteps ?? 0, cfg: cfg)
            self.busy = false
            self.busySince = nil
            if self.pendingForce {
                self.pendingForce = false
                self.tick(force: true)
            }
        }
    }

    // MARK: - 应用判定

    /// 锚点校准。锚点是「上次走够 200 步的时刻」，但它会被三件事搞坏，
    /// 不修就会变成「一戴上手表就立刻挨骂」。
    private func saneAnchor(now: Date, cfg: Config) -> Date {
        let stored = AnchorStore.shared.anchor

        // 1) 锚点落在将来：调过系统时间或换了时区。照用的话永远不催。
        if stored > now {
            AnchorStore.shared.reset(to: now)
            return now
        }

        // 2) 断了六个小时以上：只可能是关机或彻底没电。
        //    注意不能用「一小时没被唤醒」当依据 —— CMPedometer 是系统级记账，
        //    App 睡着的时候步数照样在记，那时候重置反而把真实进度抹掉。
        //
        // ★★ NO_RESET_ON_RESUME（2026-12-27）★★
        //
        // 用户实测：「每次点进去它都是 30 分钟从头开始」。
        // 服务器日志 09:34:14 的 restart 报的锚点是 09:32:29（= 点进 App 的那一刻），
        // 即 App 一启动就把这一轮重置了。
        //
        // 根因就是这条：充电时 App 被挂起，lastTickAt 停在充电前；
        // 重新戴上手点进主界面，now - lastTickAt > 6 小时 → reset(to: now)。
        // 于是"充一次电，回来就从 30 分钟重新开始"。
        //
        // 充电挂起**不是断档**：锚点是对的，步数也还在 CMPedometer 里记着。
        // 现在只在「系统时间明显跳变」或「锚点本身已经超出有效期」时才重置，
        // 并且改记审计，不再默默清零。
        if let last = AnchorStore.shared.lastTickAt,
           now.timeIntervalSince(last) > 24 * 3600 {
            // 24 小时没醒才是真的断档（关机 / 彻底没电 / 长期不戴）
            AnchorStore.shared.noteChain(
                "断档 \(Int(now.timeIntervalSince(last) / 3600))h 才重置锚点（超过 24h）"
            )
            AnchorStore.shared.reset(to: now)
            return now
        }

        // 3) 刚跨进生效时段：昨天夜里攒的空档不该在早上 8:00 立刻兑现。
        //    把锚点抬到时段起点，于是 8:00 一开门就有完整的一个窗口。
        //
        // ★★ WINDOW_ENTRY_ONCE（2026-12-27）★★
        //
        // 用户症状：「手表现在点进去，它就是重置了 30 分钟的，那你永远都不点了。」
        //
        // 上一版这里是 `if let start = ..., stored < start` —— **每个 tick 都判**。
        // 只要锚点早于「今天 08:00」（夜里没走满、早上刚开始），每一次 tick
        // 都把锚点抬到 08:00，界面于是永远显示「还剩 30 分钟」，等于每次点进去都重置。
        //
        // 「锚点早于起点」在跨进来之后依旧成立，**它分不开「真的跨进来」和
        // 「早就进来了」**。能分开的维度只有一个：**上一次判定在不在时段内**。
        // 所以只在「上次在时段外 → 这次在时段内」抬一次，其余情况一律尊重真实锚点。
        let start = RuleEngine.windowStart(now: now, config: cfg)
        // 上一次判定发生在 lastTickAt（tick 末尾写入）。用它去问「那时在不在时段内」，
        // 而不是再叠一层按锚点的猜测 —— 少一条自造条件，就少一处分不开的判定。
        if WindowEntry.shouldLift(now: now,
                                   storedAnchor: stored,
                                   windowStart: start,
                                   lastTickAt: AnchorStore.shared.lastTickAt,
                                   inWindow: { cfg.isActive(at: $0) }),
           let start = start {
            AnchorStore.shared.pauseAnchor(to: start, reason: "跨进生效时段，锚点抬到起点", minJump: 0)
            return start
        }

        return stored
    }

    /// 把当前状态写进 App Group 快照，并让表盘重读。
    ///
    /// **预算才是这里的硬约束，不是「越勤越好」。**
    ///
    /// watchOS 给表盘复杂功能的刷新机会是按小时计的、数量很有限
    /// （主表盘几十次量级，且同一表盘上每一格都来分摊）。超出部分
    /// 不报错、不丢日志 —— 系统**静默排队或直接丢掉**。
    ///
    /// 我们踩过的坑：4.8 把节流从 90 秒收到 60 秒、4.9 又把表盘侧
    /// 兜底从 5 分钟收到 90 秒，两个改动都在让请求变多。结果用户看到
    /// 的是「第二轮都开始催了，表盘还停在上一条」——因为真正关键的
    /// 那一次（走满归零、锚点变了）被前面几十次步数刷新挤掉了位置。
    ///
    /// 那个诡异现象也能对上：「系统来一条通知，表盘随即就刷新了」
    /// —— 请求没丢，一直排在队里，等系统因为别的事情醒一下顺手处理。
    ///
    /// 所以现在的分工：
    /// - **锚点变了（走满归零 / 重新开始）：立刻喊，不节流。** 一轮里
    ///   只会发生一两次，是全功能里最该优先通过的那一次。
    /// - **纯步数变化：5 分钟一次。** 每小时 12 次，给归零那一次留足余量。
    ///   步数新鲜度由表盘自己被系统问的时候重查 CMPedometer 补上。
    private func publishSnapshot(liveAnchor: Date, liveSteps: Int, cfg: Config) {
        SharedSnapshot.publish(anchor: liveAnchor,
                               target: cfg.targetSteps,
                               window: cfg.windowMinutes,
                               roundSteps: liveSteps,
                               enabled: cfg.enabled,
                               pausedUntil: cfg.pausedUntil)
        let now = Date()
        let anchorChanged = lastPublishedAnchor != liveAnchor
        lastPublishedAnchor = liveAnchor

        if anchorChanged {
            // 走满归零 / 新一轮开始：这是全功能里最该被系统执行的那一次。
            lastWidgetReload = now
            lastWidgetReloadAt = now
            widgetReloadCount += 1
            WidgetCenter.shared.reloadTimelines(ofKind: "WatchStepComplication")

            // 20 秒后补喊一次。
            //
            // 单个请求被系统合并进队列、或者赶上表盘正在重绘，都可能白喊。
            // 一轮只会发生一两次，多喊一次的成本可以忽略，但能把
            // 「通知说新一轮了，表盘还停在上一条」这个硬伤压下去不少。
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self else { return }
                self.widgetReloadCount += 1
                self.lastWidgetReloadAt = Date()
                WidgetCenter.shared.reloadTimelines(ofKind: "WatchStepComplication")
            }
            return
        }

        // 用户刚抬腕点进 App：这一下必须立刻刷新表盘。
        //
        // 2026-12-10 用户报的：「点到主页面再退出来，它不会同步更新」。
        // 原因就是下面那道 180 秒节流 —— 回来时快照写了，但 reload 被
        // 「距上次不到 3 分钟」挡掉了，于是表盘要等系统下次来问（约 15 分钟）
        // 或者等下一条通知把它顺手带醒。用户点进点出多少次都没用。
        //
        // 抬腕进来是**明确的、用户发起的**一次交互，而且不频繁（一小时几次），
        // 多花一次额度的代价远小于"点了也不更新"的体验损失。
        if isBackgroundNow() == false {
            lastWidgetReload = now
            lastWidgetReloadAt = now
            widgetReloadCount += 1
            WidgetCenter.shared.reloadTimelines(ofKind: "WatchStepComplication")
            return
        }

        // 纯步数变化（后台）：3 分钟一次。
        //
        // 60 秒那一版是每小时 60 次，加上表盘自己的兜底约 40 次，
        // 一小时一百多次 —— 远超系统给一块复杂功能的额度，结果就是
        // 归零那次被挤掉。300 秒（12 次/小时）又太保守：走路时表盘
        // 上的步数会落后 5 分钟，「还差 20 步」和「还差 300 步」差别太明显。
        // 180 秒是折中：请求量降到原来的四分之一，步数最多落后 3 分钟。
        guard now.timeIntervalSince(lastWidgetReload) >= 180 else { return }
        lastWidgetReload = now
        lastWidgetReloadAt = now
        widgetReloadCount += 1
        WidgetCenter.shared.reloadTimelines(ofKind: "WatchStepComplication")
    }

    private func apply(steps: Int?, anchor: Date, now: Date, cfg: Config) {
        lastCheckAt = now
        lastError = ""

        // 每轮都读一次真实环境：电量、是否插电、是否已摘下。
        // 这些是「此刻该不该吵」的唯一依据，界面也拿它显示。
        let env = SurroundingsReader.read()
        surroundings = env
        AnchorStore.shared.lastTickAt = now

        // 一次算清「此刻该不该吵」，后面所有分支共用，界面也读它。
        // 必须放在步数 guard **之前**：读不到步数时界面照样要显示
        // 「充电中，暂停」，留一个上一轮的旧值会显示成「正常」——那是骗人。
        quiet = RuleEngine.quietReason(now: now, config: cfg, surroundings: env)

        // ---- 充电 / 摘下 = 等价于「按了暂停」，锚点跟着现在走 ----
        //
        // 用户的原话：「充电其实很简单，你只要识别到在充电了，就直接在系统里
        // 给它按暂停不就好了。」
        //
        // 暂停的语义是「这段时间不算数」：拔线之后要拿到一个**完整的新窗口**，
        // 而不是「已超时 2 小时」迎头一棒。锚点就是唯一的状态，所以推进它。
        //
        // 必须无条件推（不是超时了才推）：充电两小时期间 App 就算偶尔醒一次，
        // 若只推一次，锚点会停在「上一次醒的那一刻」，拔线时最坏还是落后 30 分钟。
        //
        // 同时把判定用的步数归零：充电前攒的那些步数属于上一段，不该在这里
        // 触发「已满 200 步 → 归零 → 发一条达成通知」。人不在走，发达成通知是噪音。
        //
        // 低电量**不在**此列：它只是「省电」的理由，不是「别提醒」，更不能把
        // 锚点推走（否则走够了也不归零，会一直卡在同一轮）。
        var effAnchor = anchor
        var effSteps = steps
        if let q = quiet, q == .charging || q == .offWrist {
            effAnchor = now
            effSteps = 0
            // PAUSE_ANCHOR_V1：统一入口，行为可审计
            AnchorStore.shared.pauseAnchor(
                to: now,
                reason: q == .charging ? "充电中" : "已摘下"
            )
            stepsInWindow = 0
        }

        // ---- 「刚才在充电」事后追认 ----
        //
        // 上面那段只在「充电这一刻 App 恰好醒着」时才生效。可手表一插上电、屏幕一黑，
        // App 很快被系统挂起，那段时间一次 tick 都不会跑 —— 于是充电前排好的整条
        // 通知链照点照响，用户看到的正是「人没在走，每 3 分钟一条『还差 N 步』，
        // 一直响到点开 App 才停」。
        //
        // 链是提前写死在系统里的，App 不跑就没有任何人能撤掉它。所以只能**事后**
        // 认出这件事：电量是唯一留得下的证据 —— 十几分钟里涨 3% 只可能是插着线。
        //
        // 认定之后补一次「按暂停」：锚点推到现在（拔线后拿到完整的新窗口，
        // 而不是被「已超时两小时」迎头一棒），链整条撤掉，通知中心里那批一起清。
        // 紧接着调用的 reconcile 会按新锚点重排，所以这里撤空是安全的。
        let dft = UserDefaults.standard
        let lastPct = dft.object(forKey: "env.lastBatteryPct") as? Int
        let lastPctAt = dft.object(forKey: "env.lastBatteryPctAt") as? Date
        // ★★ CHARGE_EVIDENCE_V2（2026-12-24）★★
        //
        // 用户实测：本轮已经走了 11 分钟（还剩 19 分钟），抬腕却显示「29 分钟」，
        // 服务器日志同步出现 `plan nextIn=1798` —— 锚点被静默推到了「现在」。
        //
        // 根因就是下面这条判据太宽：**只凭「10 分钟内电量涨了 3%」** 就认定
        // 刚充过电。可 watchOS 的电量读数是整数百分比，波动 3% 在没插线时
        // 也会发生（温度、显示亮度、四舍五入）。一旦命中：
        //   ① 锚点被推到 now，**且不走 reset()** → nudgingSince 被清、轮次不动
        //   ② 下一次 sync 把这个假锚点报上去 → 服务器按 drift>=60 当成手动重开
        //   ③ 服务器排到 anchor+30 分钟，界面显示「还剩 29 分钟」
        //
        // 修法：**必须同时有两个证据**才认充电 —— 电量上涨 ≥3% **并且**
        // 此刻真的处于充电状态（batteryState 为 charging / full）。
        // 电量跳变单独出现时只记一笔日志，绝不动锚点。
        if !(quiet == .charging || quiet == .offWrist),
           env.batteryPercent >= 0, let lp = lastPct, lp >= 0,
           let lat = lastPctAt,
           now.timeIntervalSince(lat) > 10 * 60,
           env.batteryPercent - lp >= 3 {
            // 电量涨了但没在充电 —— 读数抖动，不是充电，锚点一动不动。
            if !env.charging {
                AnchorStore.shared.noteChain(
                    "电量 \(lp)%→\(env.batteryPercent)% 但未在充电：读数抖动，不动锚点"
                )
            } else {
                effAnchor = now
                effSteps = 0
                stepsInWindow = 0
                // PAUSE_ANCHOR_V1：统一入口
                AnchorStore.shared.pauseAnchor(to: now, reason: "电量 \(lp)%→\(env.batteryPercent)% 且正在充电（充电后追认）")
                AnchorStore.shared.nudgingSince = nil
                AnchorStore.shared.noteChain(
                    "电量 \(lp)%→\(env.batteryPercent)% 且正在充电（中间 \(Int(now.timeIntervalSince(lat) / 60)) 分钟没醒）：判定刚充过电，按暂停处理"
                )
                NotificationPlanner.shared.disarmRelay()
                NotificationPlanner.shared.replaceChain([], now: now) { _ in "" }
                NotificationPlanner.shared.clearDeliveredNotificationCenter()
                pendingNotifications = 0
            }
        }
        if env.batteryPercent >= 0, !(quiet == .charging) {
            dft.set(env.batteryPercent, forKey: "env.lastBatteryPct")
            dft.set(now, forKey: "env.lastBatteryPctAt")
        }

        // ---- 先认账：挂起期间链上过点的槽位可能已经真弹过了 ----
        //
        // 必须在步数 guard **之前**。以前认账放在 .nudge / .satisfied 两个分支里，
        // 于是"CMPedometer 这轮没返回"就走不到认账，而 reconcile 照样跑：
        // 它按旧状态重排链，那批"其实已经响过"的时刻又被排了一遍 → 几秒后连响。
        // 读不到步数时唯一必须做的事，就是别把已经响过的再排一遍。
        let preDelivered = NotificationPlanner.shared.consumeDelivered(now: now)
        if let d = preDelivered,
           AnchorStore.shared.lastNudgeAt == nil || d > AnchorStore.shared.lastNudgeAt! {
            AnchorStore.shared.lastNudgeAt = d
            AnchorStore.shared.nudgesToday += 1
            nudgesToday = AnchorStore.shared.nudgesToday
        }

        guard let steps = steps else {
            lastDecision = .unknown
            lastError = stepCountingAvailable ? "读不到步数（运动权限？）" : "这台设备不支持计步"
            // 读不到也要继续走通知对账（外面会调），否则会完全静默失效
            return
        }

        stepsInWindow = effSteps ?? 0
        let decision = RuleEngine.decide(anchor: effAnchor, steps: effSteps, now: now, config: cfg)
        lastDecision = decision

        // ★★ SYNC_ONCE_V1（2026-12-22）★★
        //
        // 原来这里**无条件**发一条 `sync(anchor: AnchorStore.shared.anchor)`，
        // 然后再往下走判定；如果判定是 `.satisfied`，694 行又发一条
        // `sync(anchor: now)`。同一次 tick 里两条 plan 带两个不同的锚点。
        //
        // 服务器日志铁证（2026-12-22）：
        //   05:57:57.054  plan nextIn=1791
        //   05:57:57.229  plan nextIn=85     ← 差 175ms，同一轮两条
        // 服务器后到的覆盖先到的，于是"你手动重置了，它还在按旧锚点催"，
        // 而且 nextIn 在 85 秒和 30 分钟之间来回跳 —— 用户看到的是连推两轮。
        //
        // 现在：走满时不在这里发，交给下面 694 那条用新锚点统一发。
        // 其它情况（该催/等待/时段外）照旧每轮同步，让服务器知道是哪一轮。
        if decision != .satisfied {
            // ★★ SYNC_TRACE_V1（2026-12-26）★★
            //
            // 用户实测：00:27 抬腕见「还剩 8 分钟 · 已坐 22 分钟」，
            // 但服务器同一刻按 age=1801s（已过 30 分钟）推了一条。
            // 服务器日志显示 16:26:40 推送、16:26:54 手表才报新锚点 —— 差 8 分钟。
            //
            // 说明手表内部存在**两条时间线**：一条拿去同步（服务器据此推送），
            // 一条拿去显示（界面据此倒计时）。到底哪条在哪个时刻分叉，光看
            // noteChain 的文字看不出来。
            //
            // 这里在每次 sync 前把三个值一起记下来，下次再出现直接对号：
            //   sent   = 即将报给服务器的锚点
            //   arg    = 本次判定用的 anchor（tick 传进来的）
            //   ui     = AnchorStore 当前值（界面倒计时也用这个）
            //   round  = 轮次号，能看出中间有没有开过新轮
            let sentAnchor = AnchorStore.shared.anchor
            let uiAnchor = AnchorStore.shared.anchor
            let roundNow = SharedState.roundID

            // 只在**有变化**时记一条，否则前台每秒一次 tick 会把 24 条日志几秒刷满。
            // 判断依据：锚点（精确到秒）、轮次、判定结果三者任一不同。
            let syncSig = "\(Self.hhmmss(sentAnchor))|\(Self.hhmmss(anchor))|\(roundNow)|\(Self.shortDecision(decision))"
            if syncSig != lastSyncSig {
                lastSyncSig = syncSig
                AnchorStore.shared.noteChain(
                    "→sync sent=\(Self.hhmmss(sentAnchor)) arg=\(Self.hhmmss(anchor))"
                    + " ui=\(Self.hhmmss(uiAnchor)) round=\(roundNow)"
                    + " steps=\(steps) d=\(Self.shortDecision(decision))"
                )
            }
            // ★★ LOCAL_IS_AUTHORITY（2027-01-02）★★
            //
            // 这里原来每轮 tick 都发一次 `sync(anchor:...)`，把锚点报给服务器。
            // 那是旧架构的产物 —— 服务器要靠锚点自己算"该不该催"。
            //
            // 现在服务器**不判断任何事**，只认「开始/结束/暂停」三个动作。
            // 所以这里什么都不发：一轮的起止由下面的 `.satisfied` 和暂停逻辑
            // 各自发一次即可。少了这份持续上报，
            // 也就少了"服务器锚点和本地对不上"这一整类故障。
        }

        // 2026-12-12 定案后这里不再需要"闸门"：
        // 本地只剩 `kickoff` 一条，催促阶段本来就一条本地通知都没有，
        // 两个投递者的问题从"协调"变成了"不存在"。
        // 遗留的催促链由 reconcileNotifications 开头统一清掉。

        switch decision {
        case .satisfied:
            // ★★ SATISFIED_TRACE（保留取证，但不改行为）★★
            //
            // 12-28 之后这里撤掉了 `STALE_SATISFIED_GUARD` —— 那个"补结算到
            // now - window"的做法是错的：用户走满的时刻就是 now，
            // 硬推到 30 分钟前，界面会显示「已坐 30 分」，比原来的问题更离谱。
            //
            // 只留一个埋点，用来回答"走满时两边区间是不是一样"。
            let anchorAge = now.timeIntervalSince(anchor)
            DiagUpload.ping("SATISFIED", extra: [
                "effAnchor": Int(effAnchor.timeIntervalSince1970),
                "now": Int(now.timeIntervalSince1970),
                "anchorAge": Int(anchorAge),
                "steps": effSteps ?? -1,
                "target": cfg.targetSteps,
                "windowMin": cfg.windowMinutes,
            ])

            // 挂起期间那条预排的"起来走动"可能已经被系统弹出来了（它的步数是
            // 排程时的快照，现在可能是错的）。先认账、再从通知中心撤掉，
            // 然后只发一条正确的 —— 用户不会看到"先催命、后说走够"这种自打嘴巴。
            // 走够了必须立刻撤接力 —— 否则那条 repeats 会在"已经走够"之后
            // 继续每分钟弹一次，一直弹到用户点开 App 为止。
            NotificationPlanner.shared.disarmRelay()

            // ★★ DROP_INFLIGHT_NUDGE（2026-12-26）★★
            //
            // 用户实测：刚走满 150 步，紧接着就收到「该起身走走了」，
            // 点进主界面却是「还剩 30 分钟 · 0/150」（新一轮刚起）。
            //
            // 原因是时序竞态：走满那一刻手表发 restart 给服务器，
            // 但服务器**已经按旧锚点把催促推出来了** —— 那条消息在路上，
            // restart 到得再快也追不回。通知到达时这一轮已经结束。
            //
            // 上面这段注释本来就写着"先从通知中心撤掉"，但代码里其实没有这一句。
            // 现在补上：走满瞬间清掉通知中心里我方已投递的通知，
            // 用户看到的就是后面那条"走够了"，而不是刚过期的催促。
            //
            // 注意：只清**已投递**的，不动待发表的（kickoff 要留着）。
            NotificationPlanner.shared.clearDeliveredNotificationCenter()

            // 不在这里 cancelAll：撤光和重排之间若被系统冻结，系统里一条通知都不剩，
            // 而 App 已死、没人能补。replaceChain 会自己撤掉多余槽位。

            // 走够就是 now —— 不再"补结算到 now - window"（见 SATISFIED_TRACE 注释）。
            AnchorStore.shared.reset(to: now)
            StepReader.shared.invalidateCache()
            // 走够了不能把服务器 cancel 掉 —— 它是「准数字」的唯一来源，
            // 停了之后下一轮通知正文就退回排程快照。
            // 用新 anchor 重开一轮：服务端会把首次推送排到 window 之后。
            //
            // 锚点必须是 `now`（= 判定走够的那一刻，也是 reset 写进 AnchorStore 的值），
            // **不是** `effAnchor`。2026-12-10 之前这里用的是 `now`，但 `reconcile`
            // 那条 `plan` 用的是 `anchor`（判定起点），两个网格差一步就是一次双响。
            // 走够后的新一轮 **必须立刻告诉服务器**，这是"结束靠手表"能成立的唯一方式。
            // 用 sync（锚点变了就绕过节流），别再只放一个 force plan 在气门口后面。
            //
            // ★★ WATCH_RESTART_V1（2026-12-26）★★
            //
            // 改用 restart 而不是 sync：服务端对 restart 的处理是
            // ★★ ROUND_START（2027-01-02）★★
            //
            // 走满分两条路同时走，互不依赖：
            //   ① 本地立刻归零 + 弹「走够了」（下面几行，不等任何网络）
            //   ② 告诉服务器「这一轮结束了，新的一轮开始，30 分钟后再叫我」
            //
            // 以前这里发的是 `restart(anchor:)` —— 里面还带着锚点，
            // 服务器要拿它做 drift 裁决。现在服务器只认 action，
            // 不需要知道锚点，也就不可能出现"锚点对不上"。
            NudgePush.shared.roundStart(
                window: TimeInterval(cfg.windowMinutes * 60),
                tick: TimeInterval(cfg.tickMinutes * 60),
                target: cfg.targetSteps
            )
            // 震动放在**通知真的发出去之后**（见下面 achievedNotified）。
            // 2026-12-13：这里原来是无条件 play(.success)，而后面那条
            // 「走够了」通知可能被闸门挡掉 —— 于是用户感到一震、屏幕什么都没有，
            // 完全不知道刚才那一下是什么。现在震动只跟着成功的通知走。
            // 「达成」也要有可见的反馈。否则用户只感到一震、屏幕上什么都没有，
            // 分不清是走够了还是又催一次。
            // 条件不能只看 wasNudging：App 挂起时是那条预排通知替我们催的，
            // 此时 nudgingSince 仍是 nil，但用户确实已经被催过了 —— 漏掉他更困惑。
            // 达成**每次都告诉用户**。以前只在「正在催」或「刚被催过」时才发，
            // 于是走够的那一刻屏幕上一片安静，只有一次很容易被忽略的轻震 ——
            // 用户只记得「还在差 200」，得点进来才看到早就满了。这是另一半根因。
            //
            // **不再在这里提前 clearDeliveredNotificationCenter()。**
            // 那句是「先撤后加」的一半，会让屏幕空一段时间；而 fireNow 内部
            // 现在是「先加后撤」（add 的 completion 成功后才撤旧的），
            // 外面再撤一次反而把「先加后撤」这个保证拆掉了。
            // 至于"fireNow 被 minGap 挡掉时旧条还挂着"—— 挂着比空着好：
            // 屏幕上始终有一条我方的通知，用户不会以为提醒停了。

            // 刚被催过不久，就只更新界面、不再弹第二条。
            //
            // 这是「前一条说还差 8 步、马上又来一条说走满了」的根源：
            // 预排链那条 / 服务器推送那条是**准时**弹的，弹的时候 App 还在睡；
            // App 醒过来一读步数发现已经够了，于是又发一条「已满」。
            // 两条消息本身各自都对，凑在一起就是自打嘴巴。
            //
            // 2026-12-10 修的：原来条件是 `justNudged && !isBackgroundNow()`，
            // 只有**前台**才抑制 —— 后台恰恰是最常见的情形（用户正在走路，
            // 屏幕熄着，App 被唤醒），于是后台每次都补发，双响就是这么来的。
            // 现在不分前后台：`dedupeGap` 之内一律只改界面。
            // 走够这件事本身有成功触感 + 界面文案，不缺这一个横幅。
            let quietGap = Self.dedupeGap(cfg)
            let justNudged = AnchorStore.shared.lastNudgeAt.map {
                now.timeIntervalSince($0) < quietGap
            } ?? false
            _ = justNudged   // NO_CUSTOM_HAPTICS：不再据此决定触感，保留供日志/调试
            var achievedNotified = false
            // ★★ ACHIEVED_ALWAYS（2026-12-18）★★
            //
            // 原来这里是 `if !justNudged { fireNow("走够了") }` ——
            // 只要 3 分钟内刚催过你，达成通知就被跳过。
            // 用户实测：「我走满了，通知一句话都没说，要等服务器下一条推送。」
            //
            // 而这个抑制本来是用来防「前一条说还差 8 步、马上又来一条说走满了」
            // 的双响。但两条消息语义完全不同：
            //   · 「还差 8 步」—— 提醒，可以被后面的事实顶掉
            //   · 「走够了」  —— 结果，**没有它用户就不知道这一轮结束了**
            // 宁可偶尔多一条结果通知，也不能让人不知道已经完成。
            achievedNotified = NotificationPlanner.shared.fireNow(
                body: "本轮完成 ✓ 已走够 \(cfg.targetSteps) 步（本轮 \(Int(now.timeIntervalSince(effAnchor) / 60)) 分钟），重新计时。",
                title: "走够了",
                now: now
            )
            // ★★ NO_DOUBLE_HAPTIC（2026-12-25）★★
            //
            // 用户实测：同一条提醒，有时"嗡嗡"、有时"没声音"、有时"叮"，
            // 手感和音效都对不上。查下来是**两套反馈叠在一起**：
            //   ① 通知本身带 sound（系统播"叮" + 震动）
            //   ② App 在这里再 play(.success)（手表上是一声"嗡嗡"）
            // 两者一起响，听起来就是一个说不清的复合音；扩展失败时通知没声音，
            // 就只剩 App 这记"嗡嗡"，于是"只有嗡嗡没有叮"。
            //
            // 现在：**由通知统一负责声音与震动，App 不再补 play()。**
            // 通知发出去 = 用户一定会被提示到，不需要再叠一层。
            // （achievedNotified 保留，用于判定"到底有没有弹出来"。）
            _ = achievedNotified
            nudgesToday = AnchorStore.shared.nudgesToday

        case .nudge:
            // 环境不对就别吵：充电、摘下。暂停不能让锚点永远停在很久以前 ——
            // 一充满电、一戴回手腕就立刻催，那才是最烦的。所以暂停期间锚点跟着走，
            // 恢复后重新给一个完整窗口。
            //
            // 低电量不在此列：它只让常驻会话别起（省电），提醒本身照旧。
            // 电量 20% 就静默，等于一天里有一大段时间 App 假装自己不存在。
            if let q = quiet, q != .lowBattery {
                AnchorStore.shared.nudgingSince = nil
                AnchorStore.shared.lastNudgeAt = nil
                // 后台不许撤链：充电状态在挂起边缘可能读到旧值，
                // 一撤空就再没人排回来（和 clearChain 同一个理由）。
                if isBackgroundNow() {
                    AnchorStore.shared.noteChain("≈ 后台想撤(安静:\(q))，拒绝")
                } else {
                    NotificationPlanner.shared.cancelAll()
                }
                // ★★ NO_SILENT_ANCHOR_V1（2026-12-25）★★
                //
                // 这里原来是：
                //     if now.timeIntervalSince(anchor) >= cfg.window {
                //         AnchorStore.shared.anchor = now
                //     }
                //
                // 也就是「安静状态（摘表/充电误判）下，只要本轮超时了，
                // 就把锚点静默推到 now」。它**不走 reset()**，所以 roundID /
                // achievedAt 都不动，界面上看不出任何变化，但下一次 sync 会把这个
                // 被推迟的锚点报给服务器。
                //
                // 2026-12-25 实测：10:06 走满开新一轮，10:37 手表报给服务器的锚点
                // 却是 10:24 —— 中间被这套逻辑推了 18 分钟。于是用户抬腕看到
                // 「还剩 17 分钟」，可服务器刚刚按旧锚点推过一条「该起身走走了」，
                // 两个数字互相打脸。
                //
                // 修法：**安静状态一律不动锚点。** 我们只是"不催"，没有权利
                // 改变用户这一轮的起点。真要继续，走显式的 reset 路径。
                if now.timeIntervalSince(anchor) >= cfg.window {
                    AnchorStore.shared.noteChain(
                        "≈ 安静(\(q))中超时，但锚点保持不变（不静默推进）"
                    )
                }
                nudgesToday = AnchorStore.shared.nudgesToday
                break
            }

            // 接力挂着的时候，催命由系统那条重复通知负责。
            // 这里若再 fireNudge，App 活着的每一分钟都会多弹一条 —— 正是
            // 「一分钟里好几条」的另一条来路。只在没接力时做实时催命。
            if NotificationPlanner.shared.relayArmed {
                // 必须记 nudgingSince：走够时靠 `wasNudging` 决定要不要发
                // 「走够了」那条提示。接力模式下 delivered 永远为 nil，
                // 再不记这个，用户走够了屏幕上什么都没有，分不清是走够了还是又被催。
                if AnchorStore.shared.nudgingSince == nil {
                    AnchorStore.shared.nudgingSince = now
                }
                AnchorStore.shared.noteIdle(now.timeIntervalSince(anchor))
                nudgesToday = AnchorStore.shared.nudgesToday
                longestIdle = AnchorStore.shared.longestIdle
                break
            }

            if AnchorStore.shared.nudgingSince == nil {
                AnchorStore.shared.nudgingSince = now
            }
            // 震动频率独立控制：不能每次 tick 都震，否则会变成每分钟震
            let last = AnchorStore.shared.lastNudgeAt
            let canNudge = last == nil || now.timeIntervalSince(last!) >= cfg.tick

            // 挂起期间预排的那条可能已经自己弹出来了 —— 那一条就是这次催命。
            // 认账在上面统一做过了；这里只要"刚刚已经响过"就别再补一条。
            // 用 dedupeGap 而不是 tick：tick 是"该催的间隔"，dedupeGap 是
            // "两条真提醒之间最少隔多久"，后者才是防重复的那道线。
            let recent = AnchorStore.shared.lastNudgeAt.map {
                now.timeIntervalSince($0) < Self.dedupeGap(cfg)
            } ?? false
            if recent {
                // 这一轮就是那条已经响过的，什么都不做。
            } else if canNudge {
                // 只有真发出去才记一笔。以前被去重闸门拦掉也照样记 lastNudgeAt
                // 和次数，于是计数虚高、触感序列错乱，还会把下一次机会推后。
                if fireNudge(steps: steps, anchor: anchor, now: now, cfg: cfg) {
                    AnchorStore.shared.lastNudgeAt = now
                    AnchorStore.shared.nudgesToday += 1
                }
            }
            AnchorStore.shared.noteIdle(now.timeIntervalSince(anchor))
            nudgesToday = AnchorStore.shared.nudgesToday
            longestIdle = AnchorStore.shared.longestIdle

            // 锚点已经在 switch 之前统一 sync 过了，这里不再单独 plan()：
            // 那会用判定用的 `anchor`（可能比真实锚点早几十秒）盖掉刚同步的值，
            // 服务器又得重新对齐一次。一处上报，只信一处。

            // ★★ SERVER_ALARM_KEEPALIVE（2027-01-02）★★
            //
            // 服务器现在只认「开始/结束/暂停」。如果它那边没有闹钟
            // （比如服务重启、或者我们这一轮开始时网络断了），
            // 它就永远不会叫醒我们。
            //
            // 所以每一轮进行中（waiting / nudge），只要发现"服务器最近没推过东西"
            // 且本地还没走满，就补一次 start。服务器收到会重定闹钟，
            // 且 start 是幂等的（重复 start 只是把闹钟往后挪到 window）。
            //
            // 只在**距上次推送超过一个窗口**时才补，避免每次 tick 都发。
            if !NudgePush.shared.pushAlive(maxAge: TimeInterval(cfg.windowMinutes * 60)) {
                let quiet = now.timeIntervalSince(anchor)
                // 只在"这一轮还活着、且还没到该催的点"时补。
                // 已经超时太多就交给本地 kickoff 去兜，不再追着服务器要。
                if quiet < TimeInterval(cfg.windowMinutes * 60) {
                    let last = lastAlarmKeepaliveAt ?? .distantPast
                    if now.timeIntervalSince(last) > 300 {
                        lastAlarmKeepaliveAt = now
                        NudgePush.shared.roundStart(
                            window: TimeInterval(cfg.windowMinutes * 60) - quiet,
                            tick: TimeInterval(cfg.tickMinutes * 60),
                            target: cfg.targetSteps
                        )
                        NetLog.mark("闹钟保活：距上次推送太久，补发 start（剩 \(Int(TimeInterval(cfg.windowMinutes * 60) - quiet))s）")
                    }
                }
            }

        case .waiting, .inactive, .unknown:
            // 锚点同步已经在 switch 之前统一做过了，这里不用再调。
            break
        }
    }

    /// 催命：**只有在真的发出通知时才震动**。
    ///
    /// 2026-12-13 修「莫名震一下、但没有弹窗」：
    /// 原来这里无条件 `play(...)` 一串触感，然后才去判断「要不要弹通知」，
    /// 而那个判断在服务器正常时是**恒假**（服务器负责投递，本地不该弹）。
    /// 结果就是每次 tick 到点都震一下，屏幕上什么都没有 —— 用户原话
    /// 「莫名地震动一下，怀疑是这个震动，但实际上又没有弹窗」。
    ///
    /// 现在的规矩：**震动是通知的附属品，不是独立动作。**
    /// 通知发不出去，就不震。服务器在投递时，腕上的那一下由推送本身给，
    /// 不需要 App 再补一震。
    @discardableResult
    private func fireNudge(steps: Int, anchor: Date, now: Date, cfg: Config) -> Bool {
        // 2026-12-13 定案后，催促**只由服务器负责**。
        // 本地唯一的例外是「服务器确实不通」时的兜底 —— 否则用户会几小时静默。
        // 判据用 `pushAlive`（服务器回包 active 最近确认过），不是猜。
        guard !NudgePush.shared.pushAlive(maxAge: Self.watchdogGap) else {
            // 服务器在投递：这里什么都不做（不弹、不震）。
            // 以前这里是无条件 play(...)，然后才判断要不要弹 —— 于是
            // 「震了但没有弹窗」，用户完全不知道那一下是什么。这就是根。
            return false
        }

        // 物理去重。被抑制时连震都不震。
        let gap = Self.dedupeGap(cfg)
        if let last = AnchorStore.shared.lastNudgeAt,
           now.timeIntervalSince(last) < gap {
            AnchorStore.shared.noteChain(
                "≈ 抑制重复催命 \(Int(now.timeIntervalSince(last)))s<\(Int(gap))s")
            return false
        }

        // 先决定"要不要发"，发出了才震 —— 顺序不能反。
        let delivered = NotificationPlanner.shared.fireNow(
            body: NudgeText.liveProgress(
                targetSteps: cfg.targetSteps,
                steps: steps,
                sittingMinutes: Int(now.timeIntervalSince(anchor) / 60)
            ),
            now: now
        )
        guard delivered else {
            // 通知没发出去（被闸门挡/系统限流），那就不要留一下莫名的震动。
            AnchorStore.shared.noteChain("≈ 通知未发出，不震动")
            return false
        }

        // ★★ NO_CUSTOM_HAPTICS（2026-12-25）★★
        //
        // 用户明确要求：**只要最原始的一声「叮」**，不要花活。
        //
        // 原来这里按 nudgesToday 计数播放不同序列：
        //   前 3 次 → [.notification, .retry]（两下）
        //   之后   → [.failure, .retry, .notification]（三下，0.7 秒一个）
        // 于是同一条提醒，今天第 1 次和今天的第 5 次手感完全不同 ——
        // 用户原话："震动已经五花八门了，目前感受到的都已经有三种"。
        //
        // 通知本身已经带 sound（一声叮 + 系统标准震动），
        // App 再叠序列只会制造混乱。这里全部去掉。
        AnchorStore.shared.noteChain("通知已发出（不叠加自定义触感）")
        return true
    }

    /// 两条真实提醒之间至少隔多久。
    /// 取间隔的一半（1 分钟 → 30 秒，5 分钟 → 60 秒），下限 20 秒。
    /// 上限压到 60 秒：5 分钟间隔时如果闸门放到 2.5 分钟，
    /// App 活着时的实时催命会被压成一条，反而变少。
    static func dedupeGap(_ cfg: Config) -> TimeInterval {
        return max(20, min(cfg.tick / 2, 60))
    }

    // MARK: - 通知对账（关键）

    /// 撤掉本地的「启动」通知（kickoff），并清掉遗留的催促链。
    ///
    /// 2026-12-12：语义变了。以前它撤的是那 62 条精确链，因为链里写着
    /// 「还差多少步」之类的数字，情况一变就必须重排，否则会撒谎。
    /// 现在本地只剩 `kickoff` 一条，它的正文是「该起来走走了」——
    /// **任何时刻都成立**，所以大部分情况下不需要撤，只需要在
    /// 「不该催的时候」撤掉（充电/摘下/时段外/已走够）。
    ///
    /// **后台不撤** 这条保护继续保留，理由没变：
    /// 一旦撤空而 App 随即被挂起，就再没有东西能把它排回来。
    /// 但 kickoff 例外 —— 它的意义就是"给 App 兜底"，撤掉它反而更安全
    /// 只有在明确"人不在状态上"（充电/摘下）时才允许后台撤。
    private func clearChain(_ why: String, now: Date, allowBackground: Bool = false) {
        NotificationPlanner.shared.disarmRelay()

        if isBackgroundNow() && !allowBackground {
            AnchorStore.shared.noteChain("≈ 后台想撤(\(why))，拒绝，kickoff 保留")
            return
        }
        AnchorStore.shared.noteChain("✗ 撤 kickoff(\(why))")
        NotificationPlanner.shared.purgeChainOnly()
        NotificationPlanner.shared.cancelKickoff()
        pendingNotifications = 0
    }

    private func reconcileNotifications(steps: Int?, anchor: Date, now: Date, cfg: Config) {
        // ★ 2026-12-12 定案后的形态：本地只有 `kickoff` 一条，催促全交给服务器。
        //
        // 这里放在**函数最前面**（早于任何 early return），只做一件事：
        // 清掉**遗留的催促链**。老版本装过的 62 条可能还挂在系统里，
        // 不主动清就会一直响到它们自己弹完 —— 这正是"预排显示 0 却还在响"的来源：
        // 弹出后它从待发表消失，自检页自然看不到，但未到的那些还在。
        //
        // `purgeChainOnly` **不动 kickoff**：那条负责"下一轮一定会开始"，
        // 是服务器丢一次 plan 之后唯一的兜底，任何时候都不能被连带清掉。
        NotificationPlanner.shared.purgeChainOnly()

        // 会话开关必须先算：下面每一条都是 early return，
        // 放在函数末尾就会被跳过 —— 一插上充电器那次 tick 正好命中第一个 guard，
        // 会话没释放，人却在充电，白耗电。
        //
        // **但充电时故意保持会话。** 这是「充电=暂停」能成立的前提：
        // 暂停容易，解除暂停难 —— watchOS 不会因为你拔掉线就唤醒 App。
        // 插上电就把会话关掉，App 立刻睡死，两小时后拔线没有任何东西知道，
        // 链一直是空的，正是用户报的那个「戴回手腕再也不响」。
        //
        // 而充电恰恰是全天最不缺电的工况（电池在往里灌），
        // 拿它来「守着暂停结束」几乎是免费的。手表的 batteryState 一变，
        // 下一轮 tick（≤60 秒）就能发现，立刻解除暂停、重排链。
        let holdForPower = (quiet == .charging || quiet == .offWrist)
        ExtendedSessionManager.shared.setDesired(
            cfg.enabled && cfg.isActive(at: now) && (quiet == nil || holdForPower)
        )

        // 充电 / 摘下时预排通知必须撤掉 —— 人不在状态上，弹了就是骚扰。
        //
        // 但「电量低」绝不能撤。低电量是「该省电」的理由，不是「别提醒我」的理由；
        // 阈值 20% 是一天里很容易碰到的普通状态，一撤就等于整条提醒链静默，
        // 用户只会得到「它没响」——然后以为 App 坏了。这正是「通知被压」的元凶之一。
        // 所以低电量只停常驻会话（省电的地方），兜底的那条通知留着。
        let q = RuleEngine.quietReason(now: now, config: cfg, surroundings: surroundings)
        if let q = q, q != .lowBattery {
            // 充电 / 摘下要**连后台一起撤**：人不在手边，链留着就是到点白震。
            clearChain("安静:\(q)", now: now,
                       allowBackground: (q == .charging || q == .offWrist))
            // ★★ ROUND_PAUSE（2027-01-02）★★
            //
            // 服务器现在不认 `cancel`（没有这个动作了），只认 `pause`。
            // 而且暂停用**绝对时间**：我们算好"恢复的时刻"，让服务器自己到点重启闹钟。
            //
            // 为什么不用"暂停"再"恢复"两个信号：暂停期间手表可能整个冻住，
            // 恢复信号发不出去，服务器就会永远闭嘴（12-31 就是这样哑掉的）。
            let until = cfg.pausedUntil ?? now.addingTimeInterval(Double(cfg.windowMinutes * 60))
            NudgePush.shared.roundPause(until: until)
            return
        }

        guard cfg.isActive(at: now) else {
            clearChain("非活动时段", now: now)
            // 非活动时段：暂停到下一次生效时刻（服务器自己到点恢复）
            let resumeAt = cfg.nextActiveStart(after: now) ?? now.addingTimeInterval(3600)
            NudgePush.shared.roundPause(until: resumeAt)
            return
        }

        // 已走够 → 一条都不该留
        if let s = steps, s >= cfg.targetSteps {
            clearChain("已走够\(s)步", now: now)
            return
        }

        let deadline = RuleEngine.deadline(anchor: anchor, config: cfg)

        // ---- 时刻表 = 固定网格，绝不跟着 now 漂移 ----
        //
        // 以前是 `first = max(lastNudge + tick, now + 5)`。只要 lastNudgeAt 是 nil
        // （充过电、刚启动、正好赶上"安静"分支清过它），first 就每次重建都变成
        // 「现在 + 5 秒」—— 每 tick 一次就往后挪 5 秒，于是链的起点永远对不上，
        // 每次都判定"不一样"、整链重建，而每重建一次 slot0 就是个新的 5 秒后
        // → 十几秒后又弹一条。这是"一分钟里隔几秒连发好几条"的全部机制：
        // **漂移 → 重建 → 新排期 → 又漂移**，自己喂自己。
        //
        // 现在改成挂在锚点上的固定网格：deadline + k × tick。网格点不随 now 变，
        // 于是同一个 tick 反复跑，算出来的 want 完全一样，replaceChain 直接跳过。
        // 只有当某个网格点真的过去（跨过一条提醒）时，链才降一位、重排一次 ——
        // 即每分钟最多一次，而不是每十几秒一次。
        let step = max(cfg.tick, 5)

        // ---- 接力：突破 60 条上限 ----
        //
        // 60 条 × 间隔 = 最多撑多久。1 分钟间隔只有 60 分钟，5 分钟有 5 小时。
        // 一过这个点，系统里一条待发都没有了，只能等 App 被系统唤醒才补 ——
        // 而 watchOS 的后台刷新约 4 次/小时且**不保证执行**，这就是「超过一小时
        // 要手动点一下」的全部原因：不是 App 被杀，是链用完了。
        //
        // 所以只要进了催命期、App 醒着，就换成一条 repeats 通知：只占 1 个槽位，
        // 无限期按间隔响。从这一刻起，App 之后死不死都不再影响。
        //
        // 只在「一小时之后还在生效时段内」时挂 —— repeats 触发器没法按时段
        // 自己停，跨夜挂上就是整夜响。时段末尾那一段继续用精确链兜着（它会自然停）。
        // 接力只在「精确链自己撑不住」时才用。
        // 62 条 × 5 分钟 = 5 小时，绰绰有余，用不着它；只有间隔调到 1–2 分钟时，
        // 62 条只够 1 小时，才需要这条永不耗尽的兜底。
        // 平时不用它的理由很硬：它的正文是冻结的，写进什么就一直是什么。
        let coverage = step * Double(NotificationPlanner.maxSlots)
        if now >= deadline {
            if cfg.isActive(at: now.addingTimeInterval(3600)), coverage < 7200 {
                // 本地链是唯一投递者，所以接力必须随时能挂上 —— 不看服务器死活。
                // 链用尽（长时间没醒）时由它接着每 N 分钟响一次。
                if !NotificationPlanner.shared.relayArmed {
                    let body = NudgeText.relayFrozen(tickMinutes: Int(step / 60))
                    NotificationPlanner.shared.armRelay(
                        interval: step,
                        title: NotificationPlanner.title,
                        body: body
                    ) { ok in
                        if ok {
                            AnchorStore.shared.noteChain(
                                "接力已挂：每 \(Int(step / 60)) 分钟一条，不再受 60 条上限约束")
                            // 接力接手，精确链全撤 —— 两条并存就是每次响两声。
                            // 顺序不能反：先挂上再撤，中间任何一刻系统里都有通知。
                            NotificationPlanner.shared.replaceChain([], now: Date()) { _ in "" }
                            self.pendingNotifications = 1
                        } else {
                            AnchorStore.shared.noteChain("✗ 接力排不进去，继续用精确链")
                        }
                    }
                }
                // 接力挂着（或正在挂）时不再排精确链
                if NotificationPlanner.shared.relayArmed {
                    pendingNotifications = 1
                    return
                }
            }
        } else if NotificationPlanner.shared.relayArmed {
            // 回到了窗口内（刚走够、锚点被重置）：接力必须在窗口里就撤，
            // 否则它会在窗口还没到期时按老间隔继续响。
            NotificationPlanner.shared.disarmRelay()
        }
        let gap = Swift.max(10, Swift.min(step / 2, 60))
        let lastNudge = AnchorStore.shared.lastNudgeAt

        var fires: [Date] = []
        // 起点不能早于现在。
        //
        // deadline 早于 now（已经逾期）时，t 若从 deadline 起算，整条循环
        // 62 个候选点全是过去的时刻，全被 `timeIntervalSince(now) >= -2` 跳过
        // → fires 为空。以前靠兜底勉强排 1 条，而兜底在逾期超过 5 小时时也排不出来
        // （见下面那段注释），于是链永久为空。
        // 逾期时从 now 起算，第一个点就是「现在」，立刻催一次 —— 本来就是逾期了。
        var t = Swift.max(deadline, now)
        // 只由 maxSlots 决定链有多长，不再另设"从现在起 24 分钟内"的截断。
        // 那个截断和旧的 maxSlots = 24 配套，改大之后忘了同步，于是设 30 分钟窗口时
        // first（30 分钟后）已经落在截断之外 → fires 为空 → 兜底成「只排 1 条」，
        // 响完系统里就空了，App 不醒就再也不响。用户看到的「只响一两条就没了」就是它。
        while fires.count < NotificationPlanner.maxSlots {
            if !cfg.isActive(at: t) { break }
            // 宽容 1 秒：tick 比 deadline 晚几百毫秒才跑，紧贴 deadline 的那个点
            // 会被判成"已过去"而丢掉 —— 设 5 分钟就变成 6 分钟才响（老毛病）。
            // 留着它、交给下面的 max(1, …) 变成"1 秒后响"才是对的。
            if t.timeIntervalSince(now) >= -2 {
                // 刚催过就别再排紧挨着的那个点，否则等于同一分钟里两条。
                if lastNudge == nil || Swift.abs(t.timeIntervalSince(lastNudge!)) >= gap {
                    fires.append(t)
                }
            }
            t = t.addingTimeInterval(step)
        }
        if fires.isEmpty {
            // 窗口到期那一刻本身就在生效时段之外（比如 23:59 到期、次日 8:00 才开门）。
            // 这种情况一条都不该排，也别去动现有的链 —— 等进了时段自然会重排。
            if !cfg.isActive(at: deadline) {
                AnchorStore.shared.noteChain("窗口落在时段外，链不动")
                return
            }
            // 兜底必须落在**网格点**上，绝不能用相对时间。
            //
            // 原来写的是 now + 5 秒。每一轮 tick 都会重新算出一个「5 秒后」，
            // 而它一旦响过就被认账吃掉，下一轮又生出一个新的 5 秒后 ——
            // 结果就是用户说的「步数一变动，马上又发一条」，每轮都发。
            // 用网格点则天然幂等：同一时刻反复算，算出来的还是同一条。
            //
            // **而且 k 必须从「不早于现在的第一个网格点」开始。**
            // 原来是 `deadline + k*step`、k 从 0 数到 maxSlots：
            // 逾期超过 maxSlots × step（60 × 5 分钟 = 5 小时）时，
            // 所有候选点全在过去 → fires 仍然为空 → 打一行「兜底也落在时段外，不排」
            // 然后 return。**链就此永久为空。**
            // 这正是用户报的：「充了两小时电 / 睡了一夜，戴回手腕再也不响，
            // 进 App 看预排是空的，只有点『本轮立即归零』才活。」
            // 充电两小时 + 睡八小时，逾期远远超过 5 小时，一击必中。
            let behind = now.timeIntervalSince(deadline)
            var k = behind > 1 ? (behind / step).rounded(.up) : 0
            var tries = 0.0
            while tries < Double(NotificationPlanner.maxSlots) {
                let cand = deadline.addingTimeInterval(k * step)
                if cand.timeIntervalSince(now) > 1, cfg.isActive(at: cand) {
                    fires = [cand]
                    break
                }
                k += 1
                tries += 1
            }
            if fires.isEmpty {
                AnchorStore.shared.noteChain("兜底也落在时段外，不排")
                return
            }
        }

        // ================= 2026-12-12 定案：本地只负责「启动」 =================
        //
        // 用户反复强调、我绕了很多圈才真正落地的方案：
        //
        //   启动靠手表，**每条催促只有服务器在投**，结束靠手表。
        //
        // 落地形态只有两条通知，各管一件事，永不重叠：
        //
        //   ① `ws.kickoff`（本地，**唯一**）：走够那一刻排在「新锚点 + 窗口」，
        //      id 固定 → 每轮是覆盖不是新增，系统里永远只有 1 条。
        //      它的职责只有一个：**保证下一轮一定会开始**。
        //      服务器没有自己的时钟，只认手表报上来的锚点；那次 plan 一旦丢了，
        //      服务器就永远停在上一轮（用户「几个小时没人知道」的洞）。
        //      这条就是补那个洞的。
        //   ② 服务器推送（每 tick 一条）：催促期间的**全部**提醒，扩展现查步数。
        //
        // 那 62 条精确链彻底取消 —— 它们才是「扩展现撤 2 条、App 又补回去」
        // 那个死循环的来源（`/diag` 里连续 5 条 `NSE_DROP n=2 far=2`）。
        NotificationPlanner.shared.purgeChainOnly()

        // ★★ KICKOFF_ANCHOR_V1（2026-12-24）★★
        //
        // 用户实测：23:23 走满、新一轮开始，23:26（才过 2 分钟）手腕上就弹出
        // 「该起身走走了 / 本轮 150 步 · 到点提醒你起身」。
        // 服务器日志同一时刻是 `nextIn=1539`（完全正常），**说明这条不是服务器推的**，
        // 而是本地 kickoff 立刻弹了。
        //
        // 根因：这里的 `anchor` 是函数**参数**（调用方 tick() 传进来的旧锚点）。
        // 走满那一刻 tick() 里已经 `reset` 了 AnchorStore，但传进 reconcile 的
        // 仍是重置前那个值，于是：
        //     kickoffAt = 旧锚点 + 30 分钟 = 已经过去或马上到
        // scheduleKickoff 的 `guard fireAt > now + 5` 拦不住（差值就在几秒内），
        // 于是这条「下一轮开始」的兜底通知在**新一轮刚起步时**立刻弹出 ——
        // 用户看到的就是"刚走完又被催"。
        //
        // 修法：直接用 AnchorStore 里**重置后**的真实锚点，不用参数。
        let liveAnchorForKickoff = AnchorStore.shared.anchor
        let kickoffAt = RuleEngine.deadline(anchor: liveAnchorForKickoff, config: cfg)
        // 双保险：算出来的时刻必须真的在未来至少一个 tick 之外，
        // 否则宁可撤掉这条，也不让它"现在"就响。
        if cfg.isActive(at: kickoffAt), kickoffAt.timeIntervalSince(now) > 60 {
            NotificationPlanner.shared.scheduleKickoff(
                at: kickoffAt,
                targetSteps: cfg.targetSteps,
                tickMinutes: cfg.tickMinutes)
        } else {
            NotificationPlanner.shared.cancelKickoff()
        }

        // 预排数必须来自**系统真实状态**，不是内存缓存 ——
        // 删除是异步的，内存和系统不一定是同一回事，而自检页那个数
        // 是用户判断"有没有双响"的唯一依据，不能骗人。
        NotificationPlanner.shared.auditPending { [weak self] n in
            DispatchQueue.main.async { self?.pendingNotifications = n }
        }
        AnchorStore.shared.noteChain("本地仅 kickoff \(fmt(kickoffAt))；催促交给服务器")
    }

    private func fmt(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    /// SYNC_TRACE_V1 用：HH:mm:ss，一秒的差别在排查时很关键。
    static func hhmmss(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    /// SYNC_TRACE_V1 用：判定的简称，避免自检页被长枚举名占满。
    static func shortDecision(_ d: Decision) -> String {
        switch d {
        case .satisfied: return "sat"
        case .nudge:     return "nudge"
        case .waiting:   return "wait"
        case .inactive:  return "off"
        case .unknown:   return "unk"
        }
    }

    // MARK: - 对外操作

    func reloadConfig() {
        let latest = Config.load()
        if latest != config {
            config = latest
            StepReader.shared.invalidateCache()
        }
    }

    func update(_ mutate: (inout Config) -> Void) {
        let wasEnabled = config.enabled
        let old = config
        var c = config
        mutate(&c)
        c.save()
        config = c

        // 关掉时把系统里已经排好的那条一并撤掉，否则关完还会弹一次。
        if wasEnabled && !c.enabled {
            NotificationPlanner.shared.cancelAll()
        }
        // 重新打开不该当场就震：锚点可能停在几小时前，一开就是「已经坐了 4 小时」。
        // 给一个完整的新窗口。
        if !wasEnabled && c.enabled {
            AnchorStore.shared.reset(to: Date())
        }

        // 暂停状态变化：立刻撤掉系统里已经排好的全部通知。
        // 不撤的话，按下暂停之后第一条仍会按原时刻弹 —— 那正是用户按暂停
        // 想避免的事，比不按更让人恼火。也顺手收回延长运行时，省电。
        let pausedNow = c.isPaused(at: Date())
        let pausedBefore = old.isPaused(at: Date())
        if pausedNow && !pausedBefore {
            NotificationPlanner.shared.cancelAll()
            ExtendedSessionManager.shared.setDesired(false)
            AnchorStore.shared.noteChain("已暂停，撤掉全部排期")
        }
        // 恢复：给一个完整的新窗口，别一恢复就判「已经坐了 2 小时」。
        if !pausedNow && pausedBefore {
            AnchorStore.shared.reset(to: Date())
            AnchorStore.shared.noteChain("暂停结束，重新计时")
        }

        // 窗口/间隔改过 = 重新定义「一轮」。
        //
        // 不重置锚点的话：把 30 分钟改成 2 分钟那一刻，判定看到的是「已坐 33 分钟」，
        // 立刻进入催命态 —— 用户想要的是「从两分钟开始重新计时」，不是立刻挨骂。
        // 不撤旧排期的话：系统里那条按旧参数排的通知还占着 id，会按上一轮的节奏
        // 一直响到它自己弹完为止。两处一起改，配置才会当场生效。
        let rhythmChanged = c.windowMinutes != old.windowMinutes
            || c.tickMinutes != old.tickMinutes
        if rhythmChanged && c.enabled {
            NotificationPlanner.shared.cancelAll()
            AnchorStore.shared.reset(to: Date())
        }

        // 配置一改就立刻推快照，不等下一轮 tick。
        // 用户在设置里把 200 改成 300，抬腕看表盘应该马上是 300 ——
        // 等 tick 的话可能是几分钟后，App 甚至已经睡了，那就永远不更新。
        publishSnapshot(liveAnchor: AnchorStore.shared.anchor,
                        liveSteps: stepsInWindow,
                        cfg: c)

        StepReader.shared.invalidateCache()
        tick(force: true)
    }

    /// 按 keyPath 改一个 Int 字段（设置页用，避免闭包里嵌套闭包写错）
    func set(_ keyPath: WritableKeyPath<Config, Int>, _ value: Int) {
        update { c in c[keyPath: keyPath] = value }
    }

    // MARK: - 暂停

    /// 从现在起暂停一段时长，到点自动恢复。
    func pause(for seconds: TimeInterval) {
        update { $0.pausedUntil = Date().addingTimeInterval(seconds) }
    }

    /// 暂停到「下一个 8:00」—— 晚上按一下，明早正常开始，不用惦记着恢复。
    func pauseUntilMorning() {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 8
        comps.minute = 0
        comps.second = 0
        guard var target = cal.date(from: comps) else {
            pause(for: 8 * 3600)
            return
        }
        if target <= Date() {
            target = cal.date(byAdding: .day, value: 1, to: target) ?? target
        }
        update { $0.pausedUntil = target }
    }

    /// 立刻恢复，不等暂停到期。
    func resumeNow() {
        update { $0.pausedUntil = nil }
        // 告诉服务器提前恢复（它会重新定一个 window 的闹钟）
        NudgePush.shared.roundResume()
    }

    /// 此刻是否处于暂停（含「时段外」以外的显式暂停）。
    var isPaused: Bool { config.isPaused(at: Date()) }

    func setBool(_ keyPath: WritableKeyPath<Config, Bool>, _ value: Bool) {
        update { c in c[keyPath: keyPath] = value }
    }

    /// 手动归零（比如"我刚走了但没带表"）
    func resetNow() {
        AnchorStore.shared.reset(to: Date())
        StepReader.shared.invalidateCache()
        tick(force: true)
    }

    // MARK: - 派生值（UI 用）

    var anchorDate: Date { AnchorStore.shared.anchor }

    var deadlineDate: Date { RuleEngine.deadline(anchor: anchorDate, config: config) }

    var isNudging: Bool { AnchorStore.shared.isNudging }

    func secondsRemaining(at date: Date) -> TimeInterval {
        RuleEngine.secondsUntilDeadline(anchor: anchorDate, now: date, config: config)
    }

    /// 三档状态：正常 / 快到了 / 该动了。故意不给"活秒数"，
    /// 避免表盘上出现一个越走越离谱的数字。
    enum Level { case ok, soon, overdue, off }

    func level(at date: Date) -> Level {
        guard config.isActive(at: date) else { return .off }
        // 暂停中（充电/摘下）不要显示成「该动了」—— 那时我们本来就不催。
        // 但低电量不算暂停：它只是不开常驻会话省电，通知照弹，
        // 界面要是也写成「暂停」，用户看到的就是一个自相矛盾的 App。
        if let q = quiet, q != .outsideWindow, q != .lowBattery { return .ok }
        let remain = secondsRemaining(at: date)
        if remain <= 0 { return .overdue }
        if remain <= 5 * 60 { return .soon }
        return .ok
    }

    func levelText(at date: Date) -> String {
        if let q = quiet, q != .lowBattery {
            switch q {
            case .disabled:      return "已关闭"
            case .outsideWindow: return "不在时段"
            default:             return q.label
            }
        }
        switch level(at: date) {
        case .ok: return "正常"
        case .soon: return "快到了"
        case .overdue: return "该动了"
        case .off: return "已关闭"
        }
    }

    // MARK: - 自检（验收标准第 4、5 条就靠它）

    /// 逐条核对不变量，把结论打在界面上。装上去第一件事就是跑它。
    /// 自检页那个「测试通知」按钮：15 秒后该响一条，用来验投递通路。
    /// 响不出来 → 是权限/投递问题；响得出来但晚了 → 是排程时刻问题。
    /// 自检页「请求通知授权」：再问一次系统，然后把真实状态读回界面。
    func requestNotificationAuth() {
        NotificationPlanner.shared.requestAgain()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            NotificationPlanner.shared.authorizationStatus { s in
                self?.notificationAuth = s
            }
        }
    }

    func testNotificationNow() {        selfCheckLog.insert("· 按了测试通知按钮", at: 0)
        NotificationPlanner.shared.scheduleTest(after: 15) { [weak self] msg in
            guard let self = self else { return }
            self.selfCheckLog.insert(msg, at: 0)
        }
    }

    /// 判定结果的中文说明（自检页要按人话显示，别把 enum 名甩上去）
    var decisionText: String {
        switch lastDecision {
        case .unknown: return "读不到步数"
        case .inactive: return "不在生效时段"
        case .satisfied: return "已走够，该归零"
        case .waiting: return "窗口内等待"
        case .nudge: return "已到点，该催"
        }
    }

    func runSelfCheck() {
        var log: [String] = []
        let now = Date()
        let anchor = AnchorStore.shared.anchor
        let idle = now.timeIntervalSince(anchor)

        // 0. 构建标识放在最前面：装上之后第一眼就能确认跑的是哪个包。
        //    以前三个包的 CFBundleVersion 全是 1.0(1)，装了旧包也看不出来。
        //    版本号从 Bundle 读（Bundle.main 在 watch app 里就是 watch app 自己），
        //    不走 BuildInfo —— 那个文件每次编译都被 CI 覆写，加字段等于白加。
        let sv = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let bv = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        log.append("构建 \(sv)(\(bv)) · \(BuildInfo.stamp)")

        // 0.5 运行痕迹：这是判断"到底死了没有"的唯一硬证据。
        //     bg = 后台检查次数。它一直是 0 就说明进程在后台根本没醒过。
        let store = AnchorStore.shared
        let bgAgo = store.lastBgTickAt.map { Int(now.timeIntervalSince($0) / 60) }
        let bgTxt = bgAgo.map { "\($0) 分钟前" } ?? "从未"
        log.append("· 检查 \(store.tickCount) 次，其中后台 \(store.bgTickCount) 次（最近 \(bgTxt)）")

        // 1. 锚点合理性：不该在未来，也不该比"窗口 + 1 小时"还久（除非整天没开）
        if anchor > now.addingTimeInterval(60) {
            log.append("✗ 锚点在未来（时钟跳变？）")
        } else if idle > config.window + 3600 {
            log.append("⚠ 锚点已 \(Int(idle / 60)) 分钟未更新（长时间没走够？）")
        } else {
            log.append("✓ 锚点正常，已静坐 \(Int(idle / 60)) 分钟")
        }

        // 2. 待发通知：现在是一整条链（后台死了也能按点响），上限 maxSlots
        NotificationPlanner.shared.pendingCount { [weak self] n in
            guard let self = self else { return }
            var lines = log
            if NotificationPlanner.shared.relayArmed {
                // 接力模式下"只有 1 条"是**正常且正确**的：那一条 repeats 会
                // 无限期按间隔响，不受 60 条上限约束。不写清楚会被当成坏了。
                lines.append("✓ 接力中：重复通知每 \(self.config.tickMinutes) 分钟一条（永不到期）")
            } else if n <= NotificationPlanner.maxSlots {
                lines.append("✓ 待发通知 \(n) 条（最多撑 \(n * self.config.tickMinutes) 分钟）")
            } else {
                lines.append("✗ 待发通知 \(n) 条（超过上限，对账失效）")
            }
            for row in AnchorStore.shared.chainLog.split(separator: "\n").suffix(4) {
                lines.append("· \(row)")
            }

            // 3. 通知授权
            NotificationPlanner.shared.authorizationStatus { s in
                lines.append(s == "已允许" ? "✓ 通知权限已允许" : "✗ 通知权限：\(s)（会没声音）")
                let style = NotificationPlanner.shared.lastStyleReport
                if style.isEmpty {
                    lines.append("· 样式读取中，再点一次「重新自检」")
                } else {
                    lines.append(style)
                }

                // 4. 计步 —— 本轮到底读到多少步，这是「永远差 200」唯一的硬证据
                lines.append(self.stepCountingAvailable ? "✓ 计步可用" : "✗ 设备不支持计步")
                lines.append("· 本轮 \(self.stepsInWindow) / \(self.config.targetSteps) 步 · 判定：\(self.decisionText)")

                // 5. 环境（电量/充电/摘下）与暂停原因
                let env = self.surroundings
                let b = env.batteryPercent >= 0 ? "\(env.batteryPercent)%" : "读不到"
                var flags: [String] = []
                if env.charging { flags.append("充电中") }
                if env.offWrist { flags.append("已摘下") }
                if env.lowPowerMode { flags.append("低电量模式") }
                let fs = flags.isEmpty ? "" : "（\(flags.joined(separator: "、"))）"
                lines.append("· 电量 \(b)\(fs)")
                if let q = self.quiet {
                    lines.append("· 判定：暂停（\(q.label)），不会震动")
                } else {
                    lines.append("· 判定：会按点催")
                }
                lines.append("· 生效时段：\(self.config.activeSpanText)")

                // 6. 后台能不能真的跑起来 —— 这决定「走够就立刻确认」成不成立。
                // 挂起时手表不给步数变化的回调，只能靠常驻会话自己醒着去查；
                // 会话一断，就只能等用户点进来才知道已经走够。
                let ext = ExtendedSessionManager.shared
                if ext.isRunning {
                    lines.append("✓ 常驻会话在跑（第 \(ext.segmentsStarted) 段）")
                } else {
                    let why = ext.lastEndReason.isEmpty ? "没启动" : ext.lastEndReason
                    lines.append("✗ 常驻会话没在跑：\(why)")
                }
                if let last = self.lastCheckAt {
                    let age = Int(now.timeIntervalSince(last))
                    lines.append(age < 120 ? "· 上次检查 \(age) 秒前"
                                           : "⚠ 上次检查 \(age / 60) 分钟前（后台被挂起了）")
                }
                if let p = NotificationPlanner.shared.nextFireAt {
                    let d = Int(p.timeIntervalSince(now))
                    if d >= 0 {
                        lines.append("· 待发 \(n) 条，最近 " + String(d) + " 秒后")
                    } else {
                        lines.append("· 最近一条已过期 " + String(-d) + " 秒")
                    }
                } else {
                    lines.append("· 无待发通知")
                }

                // 7. 系统里那几条到底排在几点 —— 直接看，不靠推算。
                // 「设 5 分钟却 6 分钟才响」就是靠这一行确认的。
                let fm = DateFormatter()
                fm.dateFormat = "HH:mm:ss"
                let planned = NotificationPlanner.shared.plannedFires.prefix(4)
                if planned.isEmpty {
                    lines.append("· 链内容为空（系统里没排）")
                } else {
                    let shown = planned.map { fm.string(from: $0) }.joined(separator: " ")
                    lines.append("· 排定：" + shown)
                }

                lines.append(StepsUploader.shared.statusLine())

                // 8. 表盘到底有没有被喊过 —— 数出来，别再猜。
                // 一小时都不涨，说明 reload 根本没走到，问题在 App 侧；
                // 涨得很勤但表盘不动，说明被系统预算压住了，问题在系统侧。
                let tfm = DateFormatter()
                tfm.dateFormat = "HH:mm:ss"
                let cnt = self.widgetReloadCount
                if let at = self.lastWidgetReloadAt {
                    lines.append("· 喊表盘 " + String(cnt) + " 次，最近 " + tfm.string(from: at))
                } else {
                    lines.append("· 本轮运行还没喊过表盘")
                }

                self.selfCheckLog = lines
            }
        }
    }

}
