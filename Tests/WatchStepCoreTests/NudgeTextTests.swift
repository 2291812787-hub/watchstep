import XCTest
@testable import WatchStepCore

/// 「一条说全」的文案验收。
///
/// 4.33 起文案统一成服务器口吻（「本轮…」），本地预排与实时提醒共用同一段：
/// 一条通知里同时给出「还差多少步 / 已坐多久 / 多久后再催」，不许出现两条各说一半。
final class NudgeTextTests: XCTestCase {

    // MARK: - 一条说全

    func testReminderSaysEverythingInOneLine() {
        let s = NudgeText.reminder(targetSteps: 200, steps: 63,
                                   sittingMinutes: 30, tickMinutes: 1)
        XCTAssertEqual(s, "本轮还差 137 步 · 已坐 30 分钟，1 分钟后再提醒你一次。")
        XCTAssertTrue(s.contains("137"), "必须给出还差多少步")
        XCTAssertTrue(s.contains("已坐 30 分钟"))
        XCTAssertTrue(s.contains("1 分钟后再提醒你一次"), "必须说明多久后再催")
    }

    func testTickIntervalIsSpokenAsConfigured() {
        XCTAssertEqual(NudgeText.everyText(tickMinutes: 1), "1 分钟后再提醒你一次")
        XCTAssertEqual(NudgeText.everyText(tickMinutes: 5), "5 分钟后再提醒你一次")
    }

    func testTickBelowOneIsClampedToOne() {
        // 0 或负数在配置里非法，但界面能拖到 1 为止；兜底也不会说出"0 分钟后"
        XCTAssertEqual(NudgeText.everyText(tickMinutes: 0), "1 分钟后再提醒你一次")
        XCTAssertEqual(NudgeText.everyText(tickMinutes: -3), "1 分钟后再提醒你一次")
    }

    // MARK: - 边界

    func testAlreadyReachedTarget() {
        let s = NudgeText.reminder(targetSteps: 200, steps: 200,
                                   sittingMinutes: 12, tickMinutes: 1)
        XCTAssertEqual(s, "本轮完成 ✓ 已走够 200 步，重新计时。")
        XCTAssertFalse(s.contains("分钟后再提醒"), "走够了就不该再说还会再催")
    }

    func testOverTargetDoesNotShowNegative() {
        let s = NudgeText.reminder(targetSteps: 200, steps: 999,
                                   sittingMinutes: 12, tickMinutes: 1)
        XCTAssertFalse(s.contains("-"), "剩余步数不许出现负数")
        XCTAssertEqual(s, "本轮完成 ✓ 已走够 200 步，重新计时。")
    }

    func testStepsUnavailableStillReadsNaturally() {
        // 读不到步数时说目标值，绝不编一个数字，也不许出现 nil
        let s = NudgeText.reminder(targetSteps: 200, steps: nil,
                                   sittingMinutes: 30, tickMinutes: 1)
        XCTAssertEqual(s, "本轮还没走够 200 步 · 已坐 30 分钟，1 分钟后再提醒你一次。")
        XCTAssertFalse(s.contains("nil"))
    }

    func testNegativeSittingIsClamped() {
        // 时钟跳变可能让 anchor 在未来；不许出现"已坐 -5 分钟"
        let s = NudgeText.reminder(targetSteps: 200, steps: 10,
                                   sittingMinutes: -5, tickMinutes: 1)
        XCTAssertTrue(s.contains("已坐 0 分钟"))
        XCTAssertFalse(s.contains("-5"))
    }

    // MARK: - 预排那条不说"约"

    func testApproximateKeepsExactNumbers() {
        // 预排通知的步数是排程时的快照。曾经写成「最多还差 N 步」，
        // 但判定用滑动窗口，N 会变大，那句话就成了谎话。
        // 现在如实报快照值，并把「刷新正文」交给每次 tick 的 replaceChain。
        let scheduled = NudgeText.reminder(targetSteps: 200, steps: 63, sittingMinutes: 31,
                                           tickMinutes: 1, approximate: true)
        let live = NudgeText.reminder(targetSteps: 200, steps: 63, sittingMinutes: 31,
                                      tickMinutes: 1)
        XCTAssertEqual(scheduled, "本轮还差 137 步 · 已坐 31 分钟，1 分钟后再提醒你一次。")
        XCTAssertEqual(live, "本轮还差 137 步 · 已坐 31 分钟，1 分钟后再提醒你一次。")
        XCTAssertFalse(scheduled.contains("约"), "步数不许加模糊词")
    }

    // MARK: - 和判定引擎对齐（同一条链上的两个环节）

    func testTextAgreesWithRuleEngineAtSatisfied() {
        let anchor = Date()
        let now = anchor.addingTimeInterval(31 * 60)
        let cfg = Config(enabled: true, targetSteps: 200, windowMinutes: 30, tickMinutes: 1,
                         startMinute: 0, endMinute: 0, confirmHapticOnReset: true)

        let d = RuleEngine.decide(anchor: anchor, steps: 200, now: now, config: cfg)
        XCTAssertEqual(d, .satisfied)

        let text = NudgeText.reminder(targetSteps: cfg.targetSteps, steps: 200,
                                      sittingMinutes: Int(now.timeIntervalSince(anchor) / 60),
                                      tickMinutes: cfg.tickMinutes)
        XCTAssertEqual(text, "本轮完成 ✓ 已走够 200 步，重新计时。")
    }

    func testTextAgreesWithRuleEngineAtNudge() {
        let anchor = Date()
        let now = anchor.addingTimeInterval(31 * 60)
        let cfg = Config(enabled: true, targetSteps: 200, windowMinutes: 30, tickMinutes: 1,
                         startMinute: 0, endMinute: 0, confirmHapticOnReset: true)

        let d = RuleEngine.decide(anchor: anchor, steps: 40, now: now, config: cfg)
        XCTAssertEqual(d, .nudge)

        let text = NudgeText.reminder(targetSteps: cfg.targetSteps, steps: 40,
                                      sittingMinutes: Int(now.timeIntervalSince(anchor) / 60),
                                      tickMinutes: cfg.tickMinutes)
        XCTAssertEqual(text, "本轮还差 160 步 · 已坐 31 分钟，1 分钟后再提醒你一次。")
    }
}
