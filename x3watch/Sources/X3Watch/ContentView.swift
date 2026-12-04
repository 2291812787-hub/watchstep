import SwiftUI

/// 主界面：一行当前场景 + 一整屏单字网格。
/// 点一个字就直接切，不再进二级列表翻找。
/// 计时用 Text(_, style: .timer) 交给系统渲染，一秒一秒自己走，不轮询、不耗电。
struct ContentView: View {
    @EnvironmentObject private var store: X3Store

    private var snap: X3Snapshot { store.snap }

    private let cols = Array(repeating: GridItem(.flexible(), spacing: 3), count: 4)

    var body: some View {
        ScrollView {
            VStack(spacing: 3) {
                head
                grid
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 1)
        }
        .task { await store.refresh() }
    }

    // MARK: - 顶部：当前场景，压成一行（名字用全名，计时用系统计时器）

    @ViewBuilder
    private var head: some View {
        HStack(spacing: 4) {
            if let c = snap.current {
                Text(c.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if let start = snap.startDate {
                    Text(start, style: .timer)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(.secondary)
                } else {
                    Text(x3Fmt(c.elapsed))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(store.loaded ? "点一个字开始" : "读取中…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)

        if let e = store.error {
            Text(e)
                .font(.system(size: 9))
                .foregroundStyle(.orange)
                .lineLimit(1)
        }
    }

    // MARK: - 网格：只有单字

    @ViewBuilder
    private var grid: some View {
        if snap.scenes.isEmpty {
            ProgressView().padding(.top, 6)
        } else {
            LazyVGrid(columns: cols, spacing: 3) {
                ForEach(snap.scenes) { s in
                    cell(s)
                }
            }
            .padding(.top, 1)
        }
    }

    private func cell(_ s: X3Scene) -> some View {
        let on = snap.current?.scene_id == s.id
        return Button {
            Task { await store.switchTo(s) }
        } label: {
            Text(s.short)
                .font(.system(size: 17, weight: on ? .bold : .regular, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, minHeight: 29)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(on ? Color.accentColor.opacity(0.32) : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
        .disabled(store.busy)
    }
}
