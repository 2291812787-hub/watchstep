import Foundation
import HealthKit

/// 手表**自己**读「健康」里的睡眠分段，**自己** POST 上去。手机全程不参与。
///
/// 为什么能这么做：描述文件里 `com.apple.developer.healthkit` 苹果已经签发了
/// （WatchStepWatchDev / WatchStepWatchAdHoc 都实测含这一项），只是过去的
/// 工程里从来没声明过、也没调用过 HealthKit。iLoader/Ad Hoc 都是按苹果下发的
/// 描述文件签的，所以装上就带着这个权限。
///
/// 触发策略（用户定的）：按点试，失败就等下一轮 —— 数据本身在 HealthKit 里，
/// 不在我们的队列里，所以**不需要落盘排队，也不会丢**。重读重发即可。
///   · App 一进前台（boot / 场景激活）立刻来一次
///   · 之后每轮 tick 看一次，但两次之间至少隔 30 分钟
final class HealthSleep {

    static let shared = HealthSleep()

    static let endpoint = URL(string: "https://watch.webchangming.top/push")!
    static let token = "c7bb1f13a7b29c53e81836d66a6afded"

    /// 两次自动读取的最小间隔。App 打开会走 force，不受这个限制。
    static let minInterval: TimeInterval = 1800

    private let store = HKHealthStore()
    private let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
    private let defaults = UserDefaults.standard

    private var running = false
    private var runningAt: Date?
    private var lastAttemptAt: Date?

    /// 最近一次的结果，自检页直接显示。
    private(set) var lastStatus: String = "未读"

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private init() {}

    // MARK: - 入口

    /// force = true 时忽略 30 分钟节流（App 刚打开那一刻必须立刻读）。
    func tick(force: Bool, done: ((String) -> Void)? = nil) {
        let now = Date()
        if running {
            if let t = runningAt, now.timeIntervalSince(t) < 120 {
                done?(lastStatus)
                return
            }
            running = false   // 回调没来（进程被冻住是常态），当它已经死了
        }
        if !force, let t = lastAttemptAt, now.timeIntervalSince(t) < Self.minInterval {
            done?(lastStatus)
            return
        }

        guard HKHealthStore.isHealthDataAvailable() else {
            finish("本机没有健康数据")
            done?(lastStatus)
            return
        }

        running = true
        runningAt = now
        lastAttemptAt = now

        store.requestAuthorization(toShare: [], read: [sleepType]) { [weak self] _, err in
            guard let self = self else { return }
            if let err = err as NSError? {
                // 没有 HealthKit 权限时这里会直接报错，自检页能看见原因
                self.finish("授权失败 \(err.code): \(err.localizedDescription)")
                done?(self.lastStatus)
                return
            }
            self.readNights()
        }
    }

    // MARK: - 读

    /// 一次把最近 3 个「夜」查出来，按醒来那天分组，一晚一个请求。
    /// 一晚一个请求是为了让服务端能按 date 归档（服务端本来就是按醒来日归日的）。
    private func readNights() {
        let cal = Calendar.current
        let now = Date()
        let today0 = cal.startOfDay(for: now)
        guard let start = cal.date(byAdding: .hour, value: -6, to: cal.date(byAdding: .day, value: -3, to: today0) ?? today0) else {
            finish("日期计算失败")
            return
        }

        let pred = HKQuery.predicateForSamples(withStart: start, end: now, options: [])
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
        let q = HKSampleQuery(sampleType: sleepType, predicate: pred, limit: HKObjectQueryNoLimit, sortDescriptors: sort) { [weak self] _, samples, err in
            guard let self = self else { return }
            if let err = err as NSError? {
                self.finish("查询失败 \(err.code): \(err.localizedDescription)")
                return
            }
            let list = (samples as? [HKCategorySample]) ?? []
            guard !list.isEmpty else {
                self.finish("HealthKit 里没有睡眠样本（本机读不到）")
                return
            }

            // 按「醒来那天」分组。inBed 段也一起发，服务端认得它。
            var groups: [String: [[String: Any]]] = [:]
            for s in list {
                let day = Self.dayFmt.string(from: s.endDate)
                let stage = Self.stageName(s.value)
                // 太短的碎片丢掉：苹果自己写睡眠时会有若干秒级的 inBed 噪声
                if s.endDate.timeIntervalSince(s.startDate) < 60 { continue }
                groups[day, default: []].append([
                    "start": Self.iso.string(from: s.startDate),
                    "end": Self.iso.string(from: s.endDate),
                    "stage": stage,
                ])
            }

            // 只发今天和昨天这两晚，够用了
            let days = groups.keys.sorted().suffix(2).map { $0 }
            guard !days.isEmpty else {
                self.finish("样本都太短，无可发内容（共\(list.count)条）")
                return
            }

            self.send(days: days, groups: groups, totalSamples: list.count)
        }
        store.execute(q)
    }

    /// HKCategoryValueSleepAnalysis → 服务端 stage_key() 认得的字符串。
    /// 服务端规则：含 deep→深睡、rem→快速动眼、core→核心、awake→清醒、inbed→在床。
    private static func stageName(_ v: Int) -> String {
        switch v {
        case 0: return "inBed"
        case 1: return "asleepUnspecified"
        case 2: return "awake"
        case 3: return "asleepCore"
        case 4: return "asleepDeep"
        case 5: return "asleepREM"
        default: return "asleepUnspecified"
        }
    }

    // MARK: - 发

    private func send(days: [String], groups: [String: [[String: Any]]], totalSamples: Int) {
        sendNext(days, groups: groups, index: 0, ok: 0, fail: 0, total: totalSamples)
    }

    private func sendNext(_ days: [String], groups: [String: [[String: Any]]],
                          index: Int, ok: Int, fail: Int, total: Int) {
        guard index < days.count else {
            let tail = fail == 0 ? "全部成功" : "\(fail)晚失败，等下一轮"
            finish("读到\(total)段 · \(ok)/\(days.count)晚已上传 · \(tail)")
            return
        }
        let day = days[index]
        let samples = groups[day] ?? []
        guard !samples.isEmpty else {
            sendNext(days, groups: groups, index: index + 1, ok: ok, fail: fail, total: total)
            return
        }

        // 同样的内容发过就不再重复发（省电、省服务器日志）。失败的不记账，下一轮重发。
        let lastEnd = (samples.last?["end"] as? String) ?? ""
        let sig = "\(day)#\(samples.count)#\(lastEnd)"
        if defaults.string(forKey: "hk.sent.\(day)") == sig {
            sendNext(days, groups: groups, index: index + 1, ok: ok + 1, fail: fail, total: total)
            return
        }

        let body: [String: Any] = [
            "date": day,
            "device": "watch-hk",
            "samples": samples,
        ]

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.token, forHTTPHeaderField: "X-Watch-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        NetGateway.shared.fetch(req, lane: .upload, delays: [0, 2, 6]) { [weak self] _, resp, err in
            guard let self = self else { return }
            let code = resp?.statusCode ?? 0
            let good = (err == nil && (code == 200 || code == 201))
            if good { self.defaults.set(sig, forKey: "hk.sent.\(day)") }
            self.sendNext(days, groups: groups, index: index + 1,
                          ok: ok + (good ? 1 : 0), fail: fail + (good ? 0 : 1), total: total)
        }
    }

    private func finish(_ s: String) {
        running = false
        runningAt = nil
        lastStatus = s
        defaults.set(s, forKey: "hk.lastStatus")
        defaults.set(Date(), forKey: "hk.lastAt")
    }

    /// 自检页显示用
    func statusLine() -> String {
        let s = defaults.string(forKey: "hk.lastStatus") ?? lastStatus
        guard let d = defaults.object(forKey: "hk.lastAt") as? Date else { return s }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return "\(f.string(from: d)) \(s)"
    }
}
