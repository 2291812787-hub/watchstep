import Foundation
import HealthKit

#if os(watchOS)
import WatchKit
#endif

// MARK: - 打坐计时

/// 打坐期间把手表的心率采样打开 —— 手表端能开 workout session，
/// 这是让「打坐这一段的安静心率」真正落到 HealthKit 的唯一办法（不是估算）。
@MainActor
final class SessionTimer: ObservableObject {
    static let shared = SessionTimer()

    @Published private(set) var start: Date?
    @Published private(set) var paused: TimeInterval = 0
    @Published private(set) var isPaused = false

    private var pauseAt: Date?
    #if os(watchOS)
    private var workout: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    #endif
    private var ticker: Timer?

    var isRunning: Bool { start != nil }
    var elapsed: TimeInterval {
        guard let s = start else { return 0 }
        var t = Date().timeIntervalSince(s) - paused
        if let p = pauseAt { t -= Date().timeIntervalSince(p) }
        return max(0, t)
    }

    // MARK: 开始 / 暂停 / 结束

    func begin() async {
        guard start == nil else { return }
        start = Date()
        paused = 0
        pauseAt = nil
        isPaused = false
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
        await startWorkout()
    }

    func pause() {
        guard isRunning, pauseAt == nil else { return }
        pauseAt = Date()
        isPaused = true
        #if os(watchOS)
        workout?.pause()
        #endif
    }

    func resume() {
        guard let p = pauseAt else { return }
        paused += Date().timeIntervalSince(p)
        pauseAt = nil
        isPaused = false
        #if os(watchOS)
        workout?.resume()
        #endif
    }

    /// 结束并汇总。结束之后立刻调 Uploader.flush()。
    func finish() async -> Session {
        let st = start ?? Date()
        let end = Date()
        let dur = Int(elapsed)
        ticker?.invalidate(); ticker = nil
        await stopWorkout()
        start = nil; pauseAt = nil; paused = 0; isPaused = false

        let v = await Health.collect(from: st, to: end)
        let gap = v.latestSdnnAt.map { Int(end.timeIntervalSince($0)) } ?? 999999
        var (q, note) = Quality.score(sdnnSamples: v.sdnnSamples, hrSamples: v.hrSamples, gapSec: gap)

        // 整段没覆盖到 → 用最近一次的 SDNN，但必须标明它是参考值，不是这一次测的
        var sdnn = v.sdnnMs
        var source = "时域"
        if sdnn == nil {
            if let recent = await Health.latestSdnn(2) {
                sdnn = recent.1
                source = "参考：最近一次 \(Fmt.short(recent.0))"
                q = min(q, 2)
                note += "；SDNN 是最近一次的，不是打坐中测的"
            } else {
                source = "无"
            }
        }

        return Session(start: st, end: end, durationSec: dur,
                       hrAvg: v.hrAvg, hrMin: v.hrMin, hrMax: v.hrMax,
                       sdnnMs: sdnn, rmssdMs: v.rmssdMs,
                       dataQuality: q, sdnnSource: source, qualityNote: note,
                       sourceDevice: deviceName)
    }

    private var deviceName: String {
        #if os(watchOS)
        return WKInterfaceDevice.current().name
        #else
        return "iPhone"
        #endif
    }

    // MARK: 心率采样（仅在手表上真正有效）

    private func startWorkout() async {
        #if os(watchOS)
        // 只有手表端有腕上心率：WorkoutSession 让手表在一次打坐里持续采样，
        // 打坐这段的安静心率与 SDNN 才是真测的。手机端没这个能力，跳过。
        guard Health.isAvailable else { return }
        let cfg = HKWorkoutConfiguration()
        cfg.activityType = .mindAndBody
        cfg.locationType = .unknown
        do {
            let s = try HKWorkoutSession(healthStore: Health.store, configuration: cfg)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: Health.store, workoutConfiguration: cfg)
            s.startActivity(with: Date())
            b.beginCollection(withStart: Date()) { _, _ in }
            workout = s
            builder = b
        } catch {
            NSLog("workout session failed: \(error)")
        }
        #endif
    }

    private func stopWorkout() async {
        #if os(watchOS)
        guard let w = workout, let b = builder else { return }
        w.end()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            b.endCollection(withEnd: Date()) { _, _ in
                b.finishWorkout { _, _ in c.resume() }
            }
        }
        workout = nil
        builder = nil
        #endif
    }
}