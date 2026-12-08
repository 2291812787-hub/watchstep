import Foundation
import HealthKit

/// **只做一件事：有新步数样本时叫醒 App。**
///
/// 不在这里读步数 —— 步数统一由 StepReader 走 CMPedometer（手表自己的
/// 计步协处理器，本地就有，没有同步延迟）。用户戴表时不带手机，
/// HealthKit 里那块「合并账」读到的本来也是同一批手表样本，多绕一层只会更慢。
///
/// 存在的理由只有一个：**它是 watchOS 上唯一能「一有新步数就醒」的开关。**
/// 通知正文一旦排进系统就冻结了，想让「还差 N 步」跟得上腿，唯一的机会是
/// 在被唤醒的那一刻把待发的几条重写一遍。轮询做不到（后台 60 秒一次），
/// `HKObserverQuery + enableBackgroundDelivery(.immediate)` 可以。
///
/// 需要付费团队的 HealthKit 权限 —— 免费自签拿不到 background-delivery。
final class HealthSteps {
    static let shared = HealthSteps()

    private let store = HKHealthStore()
    private var observerStarted = false

    /// 被叫醒过几次、最后一次几点。自检页直接显示 ——
    /// 「实时」到底有没有生效，只有这个数能证明，不用猜。
    private(set) var lastWakeAt: Date?
    private(set) var lastWakeCount = 0
    private(set) var authOK = false
    private(set) var backgroundDeliveryOK = false

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private var stepType: HKQuantityType? {
        HKObjectType.quantityType(forIdentifier: .stepCount)
    }

    var statusLine: String {
        guard HKHealthStore.isHealthDataAvailable() else { return "不支持健康数据 · 只能轮询" }
        if !authOK { return "未授权 · 只能轮询（60 秒一次）" }
        if !backgroundDeliveryOK { return "实时唤醒没开成 · 只能轮询" }
        return "实时唤醒已开 · 已醒 \(lastWakeCount) 次，最后 \(fmt(lastWakeAt))"
    }

    func requestAuthorization() {
        guard let t = stepType else { return }
        // 只读。WatchStep 从不往健康里写任何东西。
        store.requestAuthorization(toShare: [], read: [t]) { [weak self] ok, err in
            self?.authOK = ok
            NetLog.mark("HK 授权 ok=\(ok) \(err?.localizedDescription ?? "")")
        }
    }

    func startObserver() {
        guard isAvailable, !observerStarted, let t = stepType else { return }
        observerStarted = true

        let q = HKObserverQuery(sampleType: t, predicate: nil) { [weak self] _, completion, error in
            // 必须先还给系统。completion 迟迟不调，系统会记一次失败投递，
            // 之后不再叫醒我们 —— 表现就是「刚开始准，过一会儿又不动了」。
            completion()

            guard let self = self else { return }
            self.lastWakeAt = Date()
            self.lastWakeCount += 1
            if let e = error {
                NetLog.mark("HK observer 错误 \(e.localizedDescription)")
                return
            }
            DispatchQueue.main.async {
                WatchEngine.shared.stepSamplesArrived()
            }
        }
        store.execute(q)

        store.enableBackgroundDelivery(for: t, frequency: .immediate) { [weak self] ok, err in
            self?.backgroundDeliveryOK = ok
            NetLog.mark("HK 后台投递 ok=\(ok) \(err?.localizedDescription ?? "")")
        }
    }

    private func fmt(_ d: Date?) -> String {
        guard let d = d else { return "—" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }
}
