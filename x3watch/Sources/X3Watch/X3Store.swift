import Foundation
import SwiftUI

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
            error = nil
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    func switchTo(_ id: String) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            try await X3Api.switchTo(id)
            await refresh()
            return true
        } catch {
            self.error = "切换失败：\(error.localizedDescription)"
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
