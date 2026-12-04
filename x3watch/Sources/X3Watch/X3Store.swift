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
    @Published var busy = false
    @Published var loaded = false

    private var inflight: Task<Void, Never>?

    /// 合并短时间内的多次刷新请求（比如启动 + 回到前台连续触发）。
    func refreshSoon() {
        inflight?.cancel()
        inflight = Task { await refresh() }
    }

    func refresh() async {
        do {
            let s = try await X3Api.snapshot()
            snap = s
            X3Cache.save(s)
            // 关键：告诉表盘「数据变了，立刻重画」。
            // 不调这句的话，表盘只能等它自己那条 timeline 到点，用户看到的就是
            // 「我明明点了，它还在跑自己的」。
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
            error = nil
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 乐观切换：点下去先把界面换成目标场景，网络请求在后台跑。
    /// 用户要的是「随手点一下就马上过来」，等 1~2 秒网络往返不合适。
    /// 失败再退回原来的样子。
    @discardableResult
    func switchTo(_ scene: X3Scene) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }

        let prev = snap
        let now = Date().timeIntervalSince1970
        let startMS = (now - (snap.skew ?? 0)) * 1000.0
        snap = snap.withCurrent(X3Current(scene_id: scene.id, name: scene.name,
                                          short: scene.short, emoji: scene.emoji,
                                          start_ms: startMS, elapsed: 0,
                                          today_sec: scene.today_sec))
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif

        do {
            try await X3Api.switchTo(scene.id)
            await refresh()
            return true
        } catch {
            snap = prev
            self.error = "切换失败：\(error.localizedDescription)"
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
            return false
        }
    }

    func stopTimer() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await X3Api.stop()
            await refresh()
        } catch {
            self.error = "停止失败：\(error.localizedDescription)"
        }
    }
}
