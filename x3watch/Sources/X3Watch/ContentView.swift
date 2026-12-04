import SwiftUI

/// 一屏到底：顶上一行居中显示「正在计时（全名 + 时长）」，
/// 下面整块是 4×N 的单字格子，点哪个当场切，不跳页。
struct ContentView: View {
    @EnvironmentObject private var store: X3Store
    @Environment(\.scenePhase) private var phase

    private var snap: X3Snapshot { store.snap }

    private let cols = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)

    var body: some View {
        VStack(spacing: 4) {
            header
            if let ls = store.lastSync, Date().timeIntervalSince(ls) > 45 {
                // 断网/服务端不通时，顶上那个计时还在自己走秒，会骗人。
                // 明确写出来「这是 3 分钟前的状态」。
                HStack(spacing: 1) {
                    Text("停在")
                    Text(ls, style: .relative)
                    Text("前的状态")
                }
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            }
            if let e = store.error, !e.isEmpty {
                Text(e)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            grid
        }
        // 手表四角是圆的，内容贴边就会被切掉——四周必须留出余量
        .padding(.horizontal, 7)
        .padding(.vertical, 7)
        .task {
            await store.refresh()
            // 只刷一次不够：手表切回 App 时 SwiftUI 不会重建 view，
            // .task 不会再跑，界面会一直停在启动那一刻的快照上。
            store.startPolling()
        }
        .onChange(of: phase) { _, p in
            if p == .active {
                Task { await store.refresh() }
                store.startPolling()
            } else {
                store.stopPolling()
            }
        }
        .onDisappear { store.stopPolling() }
    }

    // MARK: - 顶行：居中，名字和时长一样大

    private var header: some View {
        HStack(spacing: 5) {
            Text(snap.current?.name ?? (store.loaded ? "未在计时" : "读取中…"))
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(snap.current == nil ? Color.secondary : Color.primary)

            if let start = snap.startDate {
                // .timer 自己走秒，不用刷新、不耗电
                Text(start, style: .timer)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.secondary)
            } else {
                Text("--:--")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - 单字网格：撑满剩下的地方

    private var grid: some View {
        let scenes = snap.scenes
        let rows = max(1, Int(ceil(Double(max(scenes.count, 1)) / 4.0)))

        return GeometryReader { geo in
            let h = max(26, (geo.size.height - CGFloat(rows - 1) * 4) / CGFloat(rows))
            LazyVGrid(columns: cols, spacing: 4) {
                ForEach(scenes) { s in
                    Button {
                        store.switchTo(s)
                    } label: {
                        Text(s.short)
                            .font(.system(size: 20, weight: .medium, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity)
                            .frame(height: h)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(snap.current?.scene_id == s.id
                                          ? Color.accentColor.opacity(0.45)
                                          : Color.white.opacity(0.09))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}
