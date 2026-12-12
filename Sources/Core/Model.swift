import Foundation

// MARK: - 一次打坐

/// 字段名与服务器接收端严格对齐。session_id 固定等于 start_time，用来去重。
struct Session: Codable, Identifiable, Equatable {
    var start: Date
    var end: Date
    var durationSec: Int
    var hrAvg: Int?
    var hrMin: Int?
    var hrMax: Int?
    var sdnnMs: Double?
    /// 只有真的读到手表给的 RMSSD 才有值；读不到就是 nil（JSON 发 null）
    var rmssdMs: Double?
    var dataQuality: Int
    var sdnnSource: String
    var qualityNote: String
    var sourceDevice: String?

    var id: String { Fmt.isoLocal(start) }
    var payload: SubmitPayload {
        SubmitPayload(session_id: id,
                      start_time: Fmt.isoLocal(start),
                      end_time: Fmt.isoLocal(end),
                      duration_sec: durationSec,
                      hr_avg: hrAvg, hr_min: hrMin, hr_max: hrMax,
                      sdnn_ms: sdnnMs, rmssd_ms: rmssdMs,
                      data_quality: dataQuality,
                      sdnn_source: sdnnSource,
                      source_device: sourceDevice)
    }

    var durationText: String {
        let m = durationSec / 60, s = durationSec % 60
        return s == 0 ? "\(m) 分" : "\(m) 分 \(s) 秒"
    }
    var sdnnText: String? { sdnnMs.map { String(format: "%.1f ms", $0) } }
    var hrText: String { hrAvg.map { "\($0) bpm" } ?? "没拿到" }
}

// MARK: - 发给服务器的 JSON

struct SubmitPayload: Codable {
    var session_id: String
    var start_time: String
    var end_time: String
    var duration_sec: Int
    var hr_avg: Int?
    var hr_min: Int?
    var hr_max: Int?
    var sdnn_ms: Double?
    var rmssd_ms: Double?
    var data_quality: Int
    /// 明确写出这个 SDNN 是「时域」真测，还是「参考」最近一次
    var sdnn_source: String
    var source_device: String?
}

// MARK: - 资格判定（数据质量 1~5）

/// 只回答「这一次的数可信吗」，不改数值。
/// 规则全用秒，和服务器/账本上的口径一致：
///   5 手表在打坐中测到了 SDNN（15 分钟以内）
///   4 有 SDNN，但距今超过 15 分钟 —— 覆盖不全，不能当这一次的数用来说趋势
///   3 只有心率
///   1 几乎没有数据
enum Quality {
    static func score(sdnnSamples: Int, hrSamples: Int, gapSec: Int) -> (Int, String) {
        if sdnnSamples >= 1 && gapSec < 900 { return (5, "手表在打坐中测到了 SDNN") }
        if sdnnSamples >= 1 { return (4, "SDNN 距今 \(gapSec / 60) 分钟，覆盖不全") }
        if hrSamples >= 3 { return (3, "只有心率，手表没测 SDNN") }
        return (1, "几乎没有数据")
    }
}
