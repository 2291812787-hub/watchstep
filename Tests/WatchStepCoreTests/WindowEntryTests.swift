import XCTest
@testable import WatchStepCore

/// WINDOW_ENTRY_ONCE（2026-12-27）：
/// 「点进去就重置 30 分钟」的回归测试。
///
/// 症状：锚点早于今天 08:00 时，旧代码**每个 tick** 都把锚点抬到 08:00，
/// 界面于是永远显示「还剩 30 分钟」。修法只在
/// 「上次在时段外 → 这次在时段内」抬一次。
final class WindowEntryTests: XCTestCase {

    /// 08:00 – 00:30 的配置（用户当前的口径）。
    private var cfg: Config {
        var c = Config()
        c.startMinute = 8 * 60
        c.endMinute = 30
        return c
    }

    private func inWindow(_ c: Config) -> (Date) -> Bool { { c.isActive(at: $0) } }

    private func at(_ h: Int, _ m: Int = 0, day: Int = 27) -> Date {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 12; comps.day = day
        comps.hour = h; comps.minute = m; comps.second = 0
        return Calendar.current.date(from: comps)!
    }

    // MARK: - 核心回归

    /// 锚点停在昨晚，08:20 第一次跨进来 → 抬到 08:00（只这一次）。
    func testLiftOnceWhenEnteringWindow() {
        let c = cfg
        let now = at(8, 20)
        let stored = at(0, 10)                            // 昨晚 00:10 的锚点
        let start = RuleEngine.windowStart(now: now, config: c)
        XCTAssertEqual(start, at(8, 0))

        XCTAssertTrue(WindowEntry.shouldLift(now: now, storedAnchor: stored,
                                             windowStart: start, lastTickAt: at(7, 40),
                                             inWindow: inWindow(c)),
                      "从时段外跨进来这一次，必须抬到起点")
    }

    /// ★ 用户报的 bug：抬过之后，08:01 之后每个 tick 都不许再抬。
    func testNoLiftOnEveryLaterTick() {
        let c = cfg
        let start = at(8, 0)
        let lifted = start                                  // 上一次已抬到起点
        for m in [1, 2, 5, 10, 20, 29] {
            let now = start.addingTimeInterval(Double(m * 60))
            XCTAssertFalse(
                WindowEntry.shouldLift(now: now, storedAnchor: lifted, windowStart: start,
                                       lastTickAt: now.addingTimeInterval(-120),
                                       inWindow: inWindow(c)),
                "08:\(m) 已经在时段内，不许再把锚点抬回 08:00（那等于重置 30 分钟）"
            )
        }
    }

    /// 锚点在时段内（真实进度）—— 任何情况都不许动。
    func testAnchorInsideWindowNeverMoves() {
        let c = cfg
        XCTAssertFalse(
            WindowEntry.shouldLift(now: at(8, 25), storedAnchor: at(8, 5),
                                   windowStart: at(8, 0), lastTickAt: at(8, 20),
                                   inWindow: inWindow(c)),
            "锚点在时段内，绝不动它"
        )
    }

    /// 全天生效：没有起点，永远不抬。
    func testAllDayNeverLifts() {
        var c = Config()
        c.startMinute = 0
        c.endMinute = 0
        XCTAssertNil(RuleEngine.windowStart(now: at(9), config: c))
        XCTAssertFalse(WindowEntry.shouldLift(now: at(9), storedAnchor: at(8, 0),
                                              windowStart: nil, lastTickAt: at(7),
                                              inWindow: inWindow(c)))
    }

    /// 首装 / 清数据（没有 lastTickAt）：不知道就别动锚点。
    func testUnknownLastTickDoesNotLift() {
        let c = cfg
        XCTAssertTrue(WindowEntry.wasInside(lastTickAt: nil, inWindow: inWindow(c)),
                      "没有上一 tick 时按「已经在里面」处理")
        XCTAssertFalse(WindowEntry.shouldLift(now: at(9), storedAnchor: at(0, 5),
                                              windowStart: at(8, 0), lastTickAt: nil,
                                              inWindow: inWindow(c)))
    }

    /// 00:40 时段外：不许抬 —— 那时 windowStart 会回溯到昨天 08:00，抬了更乱。
    func testOutsideWindowNoLift() {
        let c = cfg
        let now = at(0, 40)
        XCTAssertFalse(c.isActive(at: now))
        let start = RuleEngine.windowStart(now: now, config: c)
        XCTAssertEqual(start, at(8, 0, day: 26), "01-27 00:40 的起点应是 01-26 08:00")
        XCTAssertFalse(WindowEntry.shouldLift(now: now, storedAnchor: at(0, 5),
                                              windowStart: start, lastTickAt: at(0, 35),
                                              inWindow: inWindow(c)))
    }
}