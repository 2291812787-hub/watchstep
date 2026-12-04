import Foundation
import SwiftUI
#if canImport(WidgetKit)
import WidgetKit
#endif

/// 全局唯一的数据源。前台回到 App 时刷新一次，其余时间靠 Text(.timer) 自己走秒。
@MainActor
final class X3Store: ObservableObject {
    static let shared = X3Store()

    @Published var snap: X3Snapshot = X3Cache.load() ?? .empty
    @Published var error: String?
    @Published var syncing = false
    @Published var loaded = false
    /// 最后一次真的从服务器拿到数据的时刻。界面用它告诉用户
    /// 「现在显示的是几点前的状态」，别让人对着过期的计时干等。
    @Published var lastSync: Date?

    private var inflight: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var failures = 0

    /// 用户点了、但还没送到服务器的目标场景。
    /// 原来用 `guard !busy` 直接把新的一下丢掉：上一个请求还在飞（Funnel 上
    /// 动辄两秒），这期间的点击全部静默失败，看着就是「点好几下都没反应」。
    /// 现在改成排队 + 只保留最后一个目标，点多少下都不会丢。
    private var want: X3Scene?
    private var sending = false

    /// 主界面在前台时每 2 秒跟真机对一次。原来 4 秒，手机上切完
    /// 手表这边要等小半分钟才变样。
    func startPolling() {
        X3Api.warmUp()
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                if !self.syncing && !self.sending { await self.refresh() }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refreshSoon() {
        inflight?.cancel()
        inflight = Task { await refresh() }
    }

    func refresh() async {
        syncing = true
        defer { syncing = false }
        do {
            let s = try await X3Api.snapshot()
            // 只有真的换了场景才叫醒表盘。每 2 秒无条件 reload 会把电池烧掉。
            let changed = (s.current?.scene_id != snap.current?.scene_id)
                || (s.current?.start_ms != snap.current?.start_ms)
            snap = s
            X3Cache.save(s)
            lastSync = Date()
            failures = 0
            #if canImport(WidgetKit)
            if changed { WidgetCenter.shared.reloadAllTimelines() }
            #endif
            error = nil
            loaded = true
        } catch {
            failures += 1
            // 偶尔一次抖动不用吓人；连续失败才提示。
            if failures >= 2 {
                self.error = "同步失败：\(error.localizedDescription)"
            }
        }
    }

    /// 乐观切换：点下去先把界面换成目标场景，网络请求在后台跑。
    /// 用户要的是「随手点一下就马上过来」，等 1~2 秒网络往返不合适。
    @discardableResult
    func switchTo(_ scene: X3Scene) -> Bool {
        let now = Date().timeIntervalSince1970
        let startMS = (now - (snap.skew ?? 0)) * 1000.0
        snap = snap.withCurrent(X3Current(scene_id: scene.id, name: scene.name,
                                          short: scene.short, emoji: scene.emoji,
                                          start_ms: startMS, elapsed: 0,
                                          today_sec: scene.today_sec))
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif

        want = scene
        if !sending {
            Task { await drain() }
        }
        return true
    }

    /// 把排队的切换一个个送出去，**失败就一直重试，直到真的落地**。
    ///
    /// 这是整个 App 最要紧的一段。原来失败就 refresh，refresh 又把界面拉回
    /// 服务器的旧场景 —— 于是用户看到的就是「切了又回来，等于白切」。
    /// 现在：重试期间绝不覆盖界面，退避着一直试；只有彻底放弃时才拉回并报错。
    private func drain() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }

        // 累计约 30 秒。手表抬手点一下就被挂起，所以还得靠服务端那边配合
        // （服务端一次调用内部会自己重试到落地，见 pc_web3x3.switch_to）。
        let backoff: [Double] = [0, 0.4, 0.8, 1.5, 3, 5, 8, 12]

        while let target = want {
            want = nil
            var ok = false
            var lastErr: Error?

            for (i, wait) in backoff.enumerated() {
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
                if Task.isCancelled { return }
                // 期间用户又点了别的：这次作废，直接处理新的
                if want != nil { break }
                do {
                    try await X3Api.switchTo(target.id)
                    ok = true
                    break
                } catch {
                    lastErr = error
                    // 第一次失败不打扰用户，反正还在重试
                    if i == 0 { self.error = nil }
                }
            }

            if ok {
                error = nil
                // 成功后跟服务器对一次，把 start_ms 校准成真实值
                await refresh()
            } else if want == nil {
                // 真的放弃了才把界面拉回真实现状，并且说清楚没切过去
                error = "没切过去：\(lastErr?.localizedDescription ?? "网络不通")"
                await refresh()
            }
        }
    }

    func stopTimer() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        do {
            try await X3Api.stop()
            await refresh()
        } catch {
            self.error = "停止失败：\(error.localizedDescription)"
        }
    }
}
