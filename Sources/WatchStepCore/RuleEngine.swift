import Foundation

/// 一次判定结果。纯值，无副作用 —— 所有判断都走这一个函数，
/// 前台、后台、通知对账、开机对账，调的都是它，物理上不可能有第二套逻辑。
enum Decision: Equatable {
    case inactive   // 不在生效时段 / 已关闭
    case satisfied  // 走够了
    case waiting    // 窗口还没走完
    case nudge      // 该催
    case unknown    // 读不到步数（运动权限被拒 / 硬件不支持）
}

enum RuleEngine {

    /// 唯一判定入口。
    /// - Parameters:
    ///   - anchor: 上一次走够的时刻（唯一状态）
    ///   - steps: anchor 到 now 之间的步数；nil 表示读不到
    ///   - now: 当前时刻
    ///   - config: 阈值与时段
    static func decide(anchor: Date, steps: Int?, now: Date, config: Config) -> Decision {
        guard config.isActive(at: now) else { return .inactive }
        guard let steps = steps else { return .unknown }

        // ① 走够了 → 归零。这条永远排在最前，所以"走了 1000 步还响"不可能发生。
        if steps >= config.targetSteps { return .satisfied }

        // ② 窗口已满还没走够 → 催
        if now.timeIntervalSince(anchor) >= config.window { return .nudge }

        // ③ 窗口未满 → 静默，不打扰
        return .waiting
    }

    /// 距下一次判定还有多久（用于界面显示与通知排期）
    static func deadline(anchor: Date, config: Config) -> Date {
        anchor.addingTimeInterval(config.window)
    }

    /// 距离"该被催"还有多少秒；负数表示已经超时
    static func secondsUntilDeadline(anchor: Date, now: Date, config: Config) -> TimeInterval {
        deadline(anchor: anchor, config: config).timeIntervalSince(now)
    }

    /// 查步数该从哪一刻起算。
    ///
    /// 回合制：本轮从锚点算起，累计**只增不减**，走够 target 就结束本轮、
    /// 锚点推进到当下，下一轮从零开始。
    ///
    /// 曾经用 max(锚点, now − 窗口) 的滑动窗口，代价是数字会"倒车"：
    /// 窗口一滑动，早期步数就被挤出统计，用户看到"还差 21 步"过 3 分钟变成
    /// "还差 50 步"，点进去界面也是 50（同一套口径），非常反直觉。
    ///
    /// 不再担心"锚点不推进导致无限累加"：达标即推进锚点，本轮自然归零。
    /// 一轮最多算这么久。超过就截断，免得 App 三天没打开时把几百步全算进"本轮"。
    static let maxRound: TimeInterval = 3 * 3600

    static func stepQueryStart(anchor: Date, now: Date, config: Config) -> Date {
        return max(anchor, now.addingTimeInterval(-maxRound))
    }
}
