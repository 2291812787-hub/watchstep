import Foundation

/// 「刚跨进生效时段」的判定。纯值函数，便于在 Linux 上跑测试。
///
/// WINDOW_ENTRY_ONCE（2026-12-27）
///
/// 用户症状：手表**每次点进去**都显示「还剩 30 分钟」，等于每点一次就重置一轮。
///
/// 病灶在 `WatchEngine.saneAnchor` 的第 3 条：
///
/// ```swift
/// if let start = RuleEngine.windowStart(now: now, config: cfg), stored < start {
///     AnchorStore.shared.pauseAnchor(to: start, ...)
/// }
/// ```
///
/// 它每一个 tick 都判 `stored < start`。只要锚点比「今天 08:00」更早
/// （夜里没走满、或早上刚开始），**每一次 tick 都把锚点抬到 08:00**，
/// 界面于是永远显示「还剩 30 分钟」。
///
/// 这条的本意只有一个：**真的跨进新时段时抬一次**，别把整夜的空档
/// 在 8:00 一开门就兑现成「你已经坐了 9 小时」。
///
/// 判据不能是「锚点早于起点」—— 那个条件在跨进来之后仍然成立，
/// 所以每 tick 都会命中。真正的区分维度是**上一 tick 在不在时段内**：
/// 只在「上一次判定在时段外、这一次在时段内」时抬一次。
enum WindowEntry {

    /// 上一 tick 是否在生效时段内。
    ///
    /// 读不到（首装 / 清数据 / 从没跑过）时按 `true` 处理 —— 不知道就不要动锚点，
    /// 宁可让早上第一次算得偏长一点，也不要凭空重置用户的进度。
    static func wasInside(lastTickAt: Date?,
                          inWindow: (Date) -> Bool) -> Bool {
        guard let last = lastTickAt else { return true }
        return inWindow(last)
    }

    /// 这次 tick 要不要把锚点抬到时段起点。
    ///
    /// - 只有「上次在时段外 → 这次在时段内」才返回 true（跨进来那一次）。
    /// - 已经在时段内（哪怕锚点仍早于起点）**一律不动**：那是真实进度。
    /// - 全天生效（没有起点）不动。
    static func shouldLift(now: Date,
                           storedAnchor: Date,
                           windowStart: Date?,
                           lastTickAt: Date?,
                           inWindow: (Date) -> Bool) -> Bool {
        guard let start = windowStart else { return false }
        guard inWindow(now) else { return false }
        guard !wasInside(lastTickAt: lastTickAt, inWindow: inWindow) else { return false }
        return storedAnchor < start
    }
}