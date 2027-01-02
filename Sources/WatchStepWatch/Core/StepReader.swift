import CoreMotion
import Foundation
import WatchKit

/// 计步读取。
///
/// 关键事实：这里的步数是"系统账本"，不是"我记的账"。
/// CMPedometer 会缓存历史数据，app 挂起、被系统杀掉、手表重启之后都能把
/// 这段时间的步数完整查回来 —— 所以"判断"永远不需要 app 活着。
final class StepReader {
    static let shared = StepReader()

    private let pedometer = CMPedometer()
    private let lock = NSLock()

    private var cachedValue: Int?
    private var cachedFrom: Date?
    private var cachedTo: Date?

    /// 只认手表自己的计步协处理器。
    ///
    /// 曾经想合并 HealthKit 一起取大 —— 没必要，而且会害人：
    /// 用户戴表时从不带手机，HealthKit 里那块「合并账」和 CMPedometer
    /// 读的本来就是同一批手表样本，合并只会多一层几十秒的同步延迟。
    /// 通知不准的根不在步数本身，在通知正文是预排冻结的（见 NotificationPlanner）。
    var isAvailable: Bool { CMPedometer.isStepCountingAvailable() }

    /// watchOS 上 CMPedometer 与 CMMotionActivityManager 共用「运动与健身」授权。
    ///
    /// 这是 2026-12-10 定位到的根：工程从来没申请过这个授权，
    /// 于是 queryPedometerData 恒定报 CMError 105（未授权）、步数恒为 0；
    /// 而界面读的是 HealthKit —— 那是另一套权限，所以界面有真实步数、通知却是 0/150。
    func requestAuthorization(completion: (() -> Void)? = nil) {
        guard CMMotionActivityManager.isActivityAvailable() else {
            completion?()
            return
        }
        // CoreMotion 没有 requestAuthorization：授权是在第一次真正查询数据时
        // 由系统弹窗询问的。所以这里发起一次短的 activity 查询把权限问出来
        // （起始时间必须是过去；查询本身的结果丢掉不要）。
        let end = Date()
        let start = end.addingTimeInterval(-60)
        CMMotionActivityManager().queryActivityStarting(from: start, to: end, to: .main) { _, _ in
            completion?()
        }
    }

    /// 当前授权状态，只用于诊断上报，不影响取数。
    var authorizationStatus: String {
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    /// 查 [from, to] 区间的累计步数。completion 一定在主线程回调。
    func steps(from: Date, to: Date, completion: @escaping (Int?) -> Void) {
        guard to > from else {
            completion(0)
            return
        }

        // 同一锚点、且只往前挪了一点点，直接用缓存，避免同一秒内多次查询打数据库。
        //
        // 窗口必须短。以前是 45 秒 —— 比一轮 tick（30 秒）还长，于是「走够 200 步
        // 之后点进来」这次查询拿到的仍是走够前的旧账：先判成"该催"发一条，
        // 下一轮读到真值再发"走够了"，用户手腕上就是两条互相打脸的通知。
        // 5 秒足够挡掉同一次 tick 里的重复查询，又不会把旧账带进新判定。
        //
        // STEPS_LIVE_V1（2026-12-18）：前台 3 秒刷一次时，5 秒缓存会把
        // 每一步都吃掉 —— 用户看到界面几乎不动。前台缩到 0.8 秒，
        // 后台仍是 5 秒（后台本来 60 秒一轮，缓存长点无所谓）。
        // ★★ CACHE_TTL_V2（2027-01-02）★★
        //
        // 原来前台 0.8 秒 —— 等于每秒都在重查整个 [anchor, now] 区间。
        // CMPedometer 每次重查长区间都很贵，且**每次都要等系统结算**，
        // 于是前台看着"一直在查"，实际上数字纹丝不动。
        //
        // 配合上面的 settleDelay，改成前台 3 秒缓存：
        // 3 秒读一次已结算数据，数字稳定地往前走，不再"卡住然后突然满"。
        let cacheTTL: TimeInterval = WKExtension.shared().applicationState == .background ? 10.0 : 3.0
        // ★★ SETTLE_DELAY（2027-01-02）★★
        //
        // 用户实拍：「进度条卡在 140 几不动，无论我怎么走它都不动，
        // 然后忽然有一刻就忽然满了。」
        //
        // 这是 CMPedometer 的**结算延迟**：区间终点取 `now` 时，
        // 最后一段时间系统还没算完，返回的是"已结算部分"。
        // 于是你走了 10 步，读到的还是旧值；等缓冲区刷了，数字突然跳上去。
        //
        // 修法：**终点退后几秒**，只查已经结算完的部分。
        // 代价是显示上最多晚 5 秒，换来的是每一步都能稳定反映。
        // 这比"卡住不动然后突然满"好得多。
        let settleDelay: TimeInterval = 5
        let toSettled = to.addingTimeInterval(-settleDelay)
        let effectiveTo = toSettled > from ? toSettled : to

        lock.lock()
        if let v = cachedValue, let f = cachedFrom, let t = cachedTo,
           abs(f.timeIntervalSince(from)) < 1.0,
           to >= t,
           to.timeIntervalSince(t) < cacheTTL {
            lock.unlock()
            completion(v)
            return
        }
        lock.unlock()

        // 直接查 [from, to]。不要主动把 to 往前收 ——
        // 那样等于永远少算最近一段时间，用户看到的数字只会更小。
        // CMPedometer 的记账延迟由「高频重查 + 取最大值」来消化：
        // 前台 1 秒一轮，缓冲一记账下一次就追上来了。
        pedometer.queryPedometerData(from: from, to: effectiveTo) { [weak self] data, err in
            guard let self = self else { return }
            // 取数失败一定要留痕：CMError 105 = 运动授权没给，其余码说明别的毛病。
            // 以前这个 err 被直接丢掉，diag.log 里看不出"通知里为什么是 0"。
            if let e = err as NSError? {
                NetLog.rec("步数读取失败 code=\(e.code) \(e.localizedDescription)")
            }
            let value = data?.numberOfSteps.intValue
            if let value = value {
                self.lock.lock()
                self.cachedValue = value
                self.cachedFrom = from
                self.cachedTo = effectiveTo
                self.lock.unlock()
            } else {
                self.lock.lock()
                self.cachedValue = nil
                self.cachedFrom = nil
                self.cachedTo = nil
                self.lock.unlock()
            }
            DispatchQueue.main.async { completion(value) }
        }
    }

    /// 直接读"现在"的总步数（相对某个起点），用于界面展示。
    func invalidateCache() {
        lock.lock()
        cachedValue = nil
        cachedFrom = nil
        cachedTo = nil
        lock.unlock()
    }
}
