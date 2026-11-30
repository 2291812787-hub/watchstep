import XCTest
@testable import WatchStepCore

/// 正式默认值 + 存档迁移的验收。
///
/// 现场：为了五分钟内验完机制，包里曾把默认值改成窗口 3 分钟 / 间隔 1 分钟。
/// 换回正式版时有个坑 —— 覆盖安装**不会**清 UserDefaults，旧参数会继续生效。
/// 所以 Config 里加了一个 `configVersion` 当迁移闸门：旧存档缺这个键，
/// 解码失败，整体回落到本版默认值。
final class ConfigTests: XCTestCase {

    private let key = Config.storageKey

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: key)
        super.tearDown()
    }

    // MARK: - 正式默认值

    func testOfficialDefaults() {
        let c = Config()
        XCTAssertEqual(c.targetSteps, 150)
        XCTAssertEqual(c.windowMinutes, 30, "30 分钟一轮")
        XCTAssertEqual(c.tickMinutes, 3, "没走够每 3 分钟催一次（4.x 起调过）")
        XCTAssertTrue(c.enabled)
    }

    func testDefaultWindowRunsFromEightUntilMidnight() {
        let c = Config()
        func at(_ hour: Int) -> Date {
            Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date())!
        }
        XCTAssertFalse(c.isActive(at: at(7)), "早上八点前不该催")
        XCTAssertTrue(c.isActive(at: at(8)))
        XCTAssertTrue(c.isActive(at: at(15)))
        XCTAssertTrue(c.isActive(at: at(23)), "十点之后就静默是旧默认值的 bug，现在要管到午夜")
    }

    // MARK: - 早晨的唤醒排期

    /// 4.19 的 bug：夜里不排后台唤醒，第二天 8:00 时段开始了却没人叫醒 App，
    /// 整条通知链是空的 —— 用户看到的「8:30 没提醒，点进去才激活」。
    ///
    /// 现在夜里要把这一次唤醒排到「下次时段开始」，靠的就是这个函数。
    func testNextActiveStartPointsAtTomorrowMorning() throws {
        // 显式构造，不依赖 Config() 的默认值 —— 这台 runner 的 UserDefaults
        // 会被前面的迁移测试写脏（实测拿到过 targetSteps=150 / tick=3）。
        var c = Config()
        c.enabled = true
        c.startMinute = 8 * 60
        c.endMinute = 22 * 60
        c.pausedUntil = nil
        let cal = Calendar.current

        func at(_ hour: Int, _ minute: Int = 0) -> Date {
            var comps = cal.dateComponents([.year, .month, .day], from: Date())
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            return cal.date(from: comps)!
        }

        // 凌晨两点：下一次开工是今天早上 8:00（默认 startMinute = 8*60）
        let next = try XCTUnwrap(c.nextActiveStart(after: at(2)))
        XCTAssertEqual(cal.component(.hour, from: next), 8)
        XCTAssertEqual(cal.component(.minute, from: next), 0)
        XCTAssertEqual(cal.startOfDay(for: next), cal.startOfDay(for: at(2)),
                       "凌晨两点问，答案应该是同一天的 8:00，不是明天")

        // 深夜 23:59：下一次是明天 8:00
        let tomorrow = try XCTUnwrap(c.nextActiveStart(after: at(23, 59)))
        XCTAssertEqual(cal.component(.hour, from: tomorrow), 8)
        XCTAssertEqual(cal.startOfDay(for: tomorrow),
                       cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: at(23, 59)))!)

        // 已经开工的时刻不必再问
        XCTAssertNil(c.nextActiveStart(after: at(10)))

        // 总开关关掉就没有「下一次」
        var off = Config()
        off.enabled = false
        XCTAssertNil(off.nextActiveStart(after: at(2)))
    }

    // MARK: - 迁移闸门

    /// 装过测试包留下的存档：没有 configVersion 键，参数是 3/1。
    /// 覆盖安装后必须回到 30/5，不能继续沿用测试值。
    func testLegacyArchiveWithoutVersionFallsBackToDefaults() {
        let legacy = #"{"enabled":true,"targetSteps":200,"windowMinutes":3,"tickMinutes":1,"startHour":1,"endHour":0,"confirmHapticOnReset":true}"#
        UserDefaults.standard.set(Data(legacy.utf8), forKey: key)

        let c = Config.load()
        XCTAssertEqual(c.windowMinutes, 30, "旧存档必须被丢弃，回正式默认值")
        XCTAssertEqual(c.tickMinutes, 3)
        XCTAssertEqual(c.startMinute, 8 * 60)
        XCTAssertEqual(c.configVersion, Config().configVersion,
                       "解码失败时整份回到本版默认值，版本号自然等于本版")
    }

    /// 本版存下去的存档要能原样读回（否则每次启动都被重置，用户改的东西全白改）。
    func testSavedConfigRoundTrips() {
        var c = Config()
        c.windowMinutes = 45
        c.tickMinutes = 7
        c.startMinute = 9 * 60
        c.targetSteps = 300
        c.save()

        let back = Config.load()
        XCTAssertEqual(back, c)
        XCTAssertEqual(back.windowMinutes, 45, "用户自己调过的值不许被闸门冲掉")
    }

    /// 用户把设置改回默认值时，也要真的等于默认值（避免「看起来一样但差个字段」）。
    func testSaveThenLoadKeepsDefaultsIntact() {
        Config().save()
        XCTAssertEqual(Config.load(), Config())
    }

    // MARK: - 时段边界

    func testEightToMidnightIsNotAllDay() {
        var c = Config()
        c.startMinute = 8 * 60
        c.endMinute = 0
        // 8→0 走跨午夜分支：h >= 8 || h < 0 —— 凌晨那几小时必须关掉
        func at(_ hour: Int) -> Date {
            Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date())!
        }
        XCTAssertFalse(c.isActive(at: at(0)))
        XCTAssertFalse(c.isActive(at: at(6)))
        XCTAssertTrue(c.isActive(at: at(20)))
    }
}
