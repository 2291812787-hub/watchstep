import Foundation

/// 主 App 与通知扩展**共享**的状态。
///
/// 为什么需要它（2026-12-20）：
/// 之前主 App 用 `AnchorStore`（自己的 UserDefaults），扩展用 `Local.anchor`
/// （扩展自己的 UserDefaults）。两边容器不同，谁也看不到谁，于是：
///   · 主界面走满 → 重置了 → 扩展不知道，下一条推送还说"还差 X 步"
///   · 扩展判定走满 → 写了它的锚点 → 主 App 不知道，界面还是旧的一轮
///   · 两个锚点各算各的 → 用户说的"错节"
///
/// 现在两边都走这里（App Group 容器）。
/// 扩展不能在没配 App Group 时崩 —— `suite` 为 nil 就退回标准域，
/// 行为和以前一致，只是享受不到共享。
enum SharedState {

    static let groupID = "group.top.webchangming.step"

    /// App Group 容器。没配好时返回 nil。
    static var suite: UserDefaults? {
        UserDefaults(suiteName: groupID)
    }

    private enum Key {
        static let anchor = "ws.shared.anchor"
        static let achievedAt = "ws.shared.achievedAt"
        static let roundID = "ws.shared.roundID"
    }

    // MARK: - 锚点

    /// 本轮起点。两处读写同一个值 —— 这是"只有一个真相"的核心。
    static var anchor: Date? {
        get { (suite ?? .standard).object(forKey: Key.anchor) as? Date }
        set {
            let d = suite ?? .standard
            if let v = newValue { d.set(v, forKey: Key.anchor) }
            else { d.removeObject(forKey: Key.anchor) }
        }
    }

    // MARK: - 「本轮已满」

    /// 本轮达成目标的时刻。非 nil 就表示这一轮已经结束，扩展不该再说"还差几步"。
    static var achievedAt: Date? {
        get { (suite ?? .standard).object(forKey: Key.achievedAt) as? Date }
        set {
            let d = suite ?? .standard
            if let v = newValue { d.set(v, forKey: Key.achievedAt) }
            else { d.removeObject(forKey: Key.achievedAt) }
        }
    }

    /// 轮次编号。每次重置 +1，用来判断"扩展看到的这一轮"是不是已经翻过去了。
    static var roundID: Int {
        get { (suite ?? .standard).integer(forKey: Key.roundID) }
        set { (suite ?? .standard).set(newValue, forKey: Key.roundID) }
    }

    /// 开新一轮：锚点归位、清掉达成标记、轮次 +1。
    /// 主 App 和扩展都可以调用；重复调用是幂等的（同一个 anchor 不会重复 +1）。
    static func startNewRound(anchor newAnchor: Date) {
        if let cur = anchor, abs(cur.timeIntervalSince(newAnchor)) < 1 {
            achievedAt = nil
            return
        }
        anchor = newAnchor
        achievedAt = nil
        roundID = roundID + 1
    }

    /// 标记本轮已达成。
    /// 
    /// ROUND_MARK（2026-12-21）：主 App 走满时**先调用这个**，再 reset。
    /// 顺序反了就会出用户看到的那种图：刚走满，扩展立刻按新锚点算出
    /// 「本轮还差 150 步（0/150）· 已坐 1 分钟」又催你一遍。
    /// 因为 reset 里的 startNewRound 把 achievedAt 清空了，
    /// 扩展读不到「这一轮刚结束」的痕迹，就当新一轮又该催了。
    static func markAchieved(at when: Date) {
        achievedAt = when
    }

    /// 这一轮是否已经满了（且没被新一轮覆盖）。
    static func isAchieved(now: Date = Date(), graceLimit: TimeInterval = 15 * 60) -> Bool {
        guard let a = achievedAt else { return false }
        // 达成标记只对**当前轮**有效：超过 graceLimit 还没被新一轮清掉，视为过期，
        // 免得一次达成之后所有后续推送都被吞掉。
        return now.timeIntervalSince(a) < graceLimit
    }
}