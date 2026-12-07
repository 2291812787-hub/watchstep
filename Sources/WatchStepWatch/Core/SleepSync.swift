import Foundation

/// 睡眠同步：服务器侧的睡眠数据来自 iPhone 快捷指令推送的「健康」睡眠。
/// Sideload 包拿不到 HealthKit entitlement（iLoader 用自己的个人团队重签），
/// 所以手表本地读不到睡眠，只能从这里拉当天结果，塞进共享快照给界面和小组件用。
enum SleepSync {
    static let endpoint = "https://watch.webchangming.top/sleep"
    static let token = "c7bb1f13a7b29c53e81836d66a6afded"

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static var today: String { dayFmt.string(from: Date()) }

    static func refresh(_ done: ((Int?) -> Void)? = nil) {
        let day = today
        var comps = URLComponents(string: endpoint)
        comps?.queryItems = [
            URLQueryItem(name: "date", value: day),
            URLQueryItem(name: "k", value: token),
        ]
        guard let url = comps?.url else { done?(nil); return }

        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: req) { data, _, _ in
            var result: Int?
            defer { done?(result) }
            guard let data = data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let items = obj["items"] as? [[String: Any]],
                  !items.isEmpty
            else { return }

            let it = items.first(where: { ($0["date"] as? String) == day }) ?? items[0]
            let mins = num(it["asleep_min"]) ?? num(it["asleepMin"]) ?? num(it["minutes"]) ?? 0
            guard mins > 0 else { return }

            if let d = it["date"] as? String, d == day {
                result = Int(mins.rounded())
                SharedSnapshot.setSleep(minutes: result!, day: d)
            } else {
                result = Int(mins.rounded())
                SharedSnapshot.setSleep(minutes: result!, day: day)
            }
        }.resume()
    }

    private static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }
}
