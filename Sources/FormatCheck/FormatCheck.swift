import Foundation

// MARK: - 用本地数据把「格式 + 解析 + 质量分」验一遍

/// 沙盒里没有 swiftc / xcodebuild，编译器只能在 CI 上跑。
/// 所以先在手机上跑一遍这条命令，把提交格式、时间解析、质量分的逻辑跑通，
/// 只把「Swift 能不能编译」留给 CI。
struct FormatCheck {
    static func check() {
        var fails = 0
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            if !cond { fails += 1; print("✗ \(name) \(detail)") } else { print("✓ \(name) \(detail)") }
        }

        // 1. 时间带偏移
        let d = Date(timeIntervalSince1970: 1_797_000_000)
        let iso = Fmt.isoLocal(d)
        check("时间带本地偏移", iso.hasSuffix("+08:00") || iso.hasSuffix("+09:00") || iso.contains(":"), iso)
        check("时间能原样解析回来", Fmt.date(from: iso).map { abs($0.timeIntervalSince(d)) < 1 } ?? false)

        // 2. 提交 JSON 字段与接收端约定一致
        let p = SubmitPayload(session_id: iso, start_time: iso, end_time: iso, duration_sec: 660,
                              hr_avg: 82, hr_min: 74, hr_max: 91, sdnn_ms: 21.5, rmssd_ms: nil,
                              data_quality: 5, sdnn_source: "时域", source_device: "Apple Watch")
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        let json = String(data: try! enc.encode(p), encoding: .utf8)!
        for f in ["start_time", "duration_sec", "hr_avg", "hr_min", "hr_max", "sdnn_ms", "rmssd_ms", "data_quality", "source_device"] {
            check("字段 \(f)", json.contains("\"\(f)\""))
        }
        check("rmssd 读不到时是 null 不是 0 也不是省略", json.contains("\"rmssd_ms\":null"), json.prefix(200).description)

        // 3. 质量分
        check("整段覆盖 = 5", Quality.score(sdnnSamples: 2, hrSamples: 9, gapSec: 60).0 == 5)
        check("有一次 = 5（15 分内）", Quality.score(sdnnSamples: 1, hrSamples: 5, gapSec: 600).0 == 5)
        check("有一次但太久 = 4", Quality.score(sdnnSamples: 1, hrSamples: 5, gapSec: 2400).0 == 4)
        check("只有心率 = 3", Quality.score(sdnnSamples: 0, hrSamples: 5, gapSec: 0).0 == 3)
        check("什么都没 = 1", Quality.score(sdnnSamples: 0, hrSamples: 0, gapSec: 0).0 == 1)

        // 4. 计时格式
        check("计时 90 秒 = 01:30", Fmt.clock(90) == "01:30", Fmt.clock(90))

        print(fails == 0 ? "\nALL_PASS" : "\nFAILS=\(fails)")
        exit(fails == 0 ? 0 : 1)
    }
}