import Foundation

/// 唯一状态源。
///
/// 设计要点（对应那个 200 块 app 的 bug）：
/// - 全 app 只有 `anchor` 一个时间锚点，"还剩多久"永远现算，不存第二份。
/// - 不存在"前台计时器"和"后台计时器"，所以不可能出现两套逻辑。
/// - 读不到锚点就用当前时间重建：数据丢最多损失一轮窗口，绝不能崩、不能乱。
final class AnchorStore {
    static let shared = AnchorStore()

    private let d = UserDefaults.standard

    private enum K {
        static let anchor = "ws.anchor"
        static let nudgingSince = "ws.nudgingSince"
        static let lastNudgeAt = "ws.lastNudgeAt"
        static let lastResetAt = "ws.lastResetAt"
        static let day = "ws.day"
        static let nudgesToday = "ws.nudgesToday"
        static let longestIdle = "ws.longestIdle"
        static let lastTickAt = "ws.lastTickAt"
        static let lastBgTickAt = "ws.lastBgTickAt"
        static let tickCount = "ws.tickCount"
        static let bgTickCount = "ws.bgTickCount"
        static let chainLog = "ws.chainLog"
    }

    // MARK: - 锚点

    /// 上一次"走够"的时刻。
    ///
    /// SHARED_ANCHOR（2026-12-20）：读写都走 `SharedState`（App Group 容器），
    /// 这样通知扩展看到的是**同一个锚点**。以前两处各存一份，
    /// 用户看到的就是"错节"：主界面 25 分钟、通知说 78 分钟。
    var anchor: Date {
        get {
            if let t = SharedState.anchor { return t }
            let now = Date()
            SharedState.anchor = now
            return now
        }
        set { SharedState.anchor = newValue }
    }

    var lastResetAt: Date? {
        get { d.object(forKey: K.lastResetAt) as? Date }
        set {
            if let v = newValue { d.set(v, forKey: K.lastResetAt) }
            else { d.removeObject(forKey: K.lastResetAt) }
        }
    }

    // MARK: - 催命状态

    /// 非 nil 表示当前正处于"正在催"的状态，值是第一次开催的时刻。
    var nudgingSince: Date? {
        get { d.object(forKey: K.nudgingSince) as? Date }
        set {
            if let v = newValue { d.set(v, forKey: K.nudgingSince) }
            else { d.removeObject(forKey: K.nudgingSince) }
        }
    }

    var isNudging: Bool { nudgingSince != nil }

    /// 上一次真正发出震动的时刻，用来限制震动频率（否则每次 tick 都震）。
    var lastNudgeAt: Date? {
        get { d.object(forKey: K.lastNudgeAt) as? Date }
        set {
            if let v = newValue { d.set(v, forKey: K.lastNudgeAt) }
            else { d.removeObject(forKey: K.lastNudgeAt) }
        }
    }

    /// 上一次真正跑判定的时刻。
    /// 用来自检「中间是不是断了很久」——手表关机两天再开，
    /// 锚点是两天前，照用的话一戴就立刻挨催。
    var lastTickAt: Date? {
        get { d.object(forKey: K.lastTickAt) as? Date }
        set {
            if let v = newValue { d.set(v, forKey: K.lastTickAt) }
            else { d.removeObject(forKey: K.lastTickAt) }
        }
    }

    // MARK: - 运行痕迹（只为自检能回答"后台到底还在不在跑"）

    /// 累计跑过的判定次数，以及其中几次发生在 App 不在前台时。
    /// 前台跑得再好也不算数——问题从来只在屏幕黑掉之后。
    var tickCount: Int {
        get { d.integer(forKey: K.tickCount) }
        set { d.set(newValue, forKey: K.tickCount) }
    }

    var bgTickCount: Int {
        get { d.integer(forKey: K.bgTickCount) }
        set { d.set(newValue, forKey: K.bgTickCount) }
    }

    /// 链的变动流水（最近 8 条，含时间、原因、最终条数）。
    /// 这是唯一能回答「提醒是什么时候、因为什么变空的」的证据。
    var chainLog: [String] {
        get { (d.array(forKey: K.chainLog) as? [String]) ?? [] }
        set { d.set(Array(newValue.suffix(24)), forKey: K.chainLog) }
    }

    func noteChain(_ line: String) {
        var l = chainLog
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        l.append("\(f.string(from: Date())) \(line)")
        chainLog = l
    }

    /// 最后一次在后台跑判定的时刻。若它一直停在"你合上屏幕那一刻"，
    /// 说明进程早被挂起了，后面所有催命都不会发生。
    var lastBgTickAt: Date? {
        get { d.object(forKey: K.lastBgTickAt) as? Date }
        set {
            if let v = newValue { d.set(v, forKey: K.lastBgTickAt) }
            else { d.removeObject(forKey: K.lastBgTickAt) }
        }
    }

    // MARK: - 当日统计

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func rollDayIfNeeded() {
        let today = Self.dayFormatter.string(from: Date())
        if d.string(forKey: K.day) != today {
            d.set(today, forKey: K.day)
            d.set(0, forKey: K.nudgesToday)
            d.set(0, forKey: K.longestIdle)
        }
    }

    var nudgesToday: Int {
        get { rollDayIfNeeded(); return d.integer(forKey: K.nudgesToday) }
        set { rollDayIfNeeded(); d.set(newValue, forKey: K.nudgesToday) }
    }

    var longestIdle: TimeInterval {
        get { rollDayIfNeeded(); return d.double(forKey: K.longestIdle) }
        set { rollDayIfNeeded(); d.set(newValue, forKey: K.longestIdle) }
    }

    func noteIdle(_ interval: TimeInterval) {
        if interval > longestIdle { longestIdle = interval }
    }

    /// 走够 → 归零。这是**正常流程**唯一允许写锚点的地方。
    func reset(to now: Date) {
        lastResetAt = now
        nudgingSince = nil
        lastNudgeAt = nil
        // SHARED_STATE（2026-12-20）：让扩展知道这一轮已经在 now 结束。
        // 不知道的话，下一条推送还会按旧锚点算"还差 X 步"或再判一次"已满"。
        //
        // 注意顺序：先 startNewRound（它比较的是**旧**锚点），再写 anchor。
        // 反过来的话 startNewRound 看到"锚点已经是 now"会直接返回，
        // 达成标记和轮次都不会更新 —— 那等于什么都没做。
        SharedState.startNewRound(anchor: now)
        anchor = now
    }

    /// 暂停（充电 / 摘下 / 误判）时把锚点推到现在 —— **必须走这个入口**。
    ///
    /// PAUSE_ANCHOR_V1（2026-12-25）
    ///
    /// 用户实测：10:06 走满开新一轮，10:37 手表报给服务器的锚点却是 10:24，
    /// 中间被推了 18 分钟。原因是散落在 WatchEngine 里的几处
    /// `AnchorStore.shared.anchor = now` 各自为政：有的走 reset（会推进轮次），
    /// 有的直接赋值（什么都不动），行为不一致，也无从审计。
    ///
    /// 现在统一：**暂停场景一律走这里**。它会
    ///   · 更新 anchor（这是唯一目的）
    ///   · 记一条 noteChain（哪一次推进、因为什么），便于事后追
    ///   · **不**改 roundID / achievedAt（暂停不是"新一轮"，不能冒充走够）
    ///
    /// - Parameters:
    ///   - now: 推到的时刻
    ///   - reason: 审计用的原因（"充电"/"摘下"/"充电误判"…）
    ///   - minJump: 只有跳动超过这个秒数才记审计（避免每分钟刷日志）
    @discardableResult
    func pauseAnchor(to now: Date, reason: String, minJump: TimeInterval = 300) -> Bool {
        let jump = now.timeIntervalSince(anchor)
        guard abs(jump) > 1 else { return false }
        anchor = now
        if jump > minJump {
            noteChain("\(reason)：锚点推到现在（+\(Int(jump))s）")
        }
        return true
    }
}
