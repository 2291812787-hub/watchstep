import Foundation

// MARK: - 时间

/// 发给服务器的时间一律带本地偏移（+08:00），服务器按字面解析。
struct Fmt {
    private static var full: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
        return f
    }

    static func isoLocal(_ d: Date) -> String {
        let f = full
        f.timeZone = TimeZone.current
        return f.string(from: d)
    }

    static func date(from iso: String) -> Date? {
        let f = full
        f.timeZone = TimeZone.current
        return f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }

    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }

    /// 秒 → mm:ss（打坐计时）
    static func clock(_ s: TimeInterval) -> String {
        let t = max(0, Int(s.rounded()))
        return String(format: "%02d:%02d", t / 60, t % 60)
    }
}