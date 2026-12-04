import SwiftUI

/// 主界面：大字号显示当前场景 + 计时。
/// 计时用 Text(_, style: .timer) 交给系统渲染，一秒一秒自己走，不轮询、不耗电。
struct ContentView: View {
    @EnvironmentObject private var store: X3Store
    @State private var showPicker = false

    private var snap: X3Snapshot { store.snap }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                if let c = snap.current {
                    Text(c.emoji)
                        .font(.system(size: 30))

                    Text(c.name)
                        .font(.system(size: 21, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)

                    if let start = snap.startDate {
                        Text(start, style: .timer)
                            .font(.system(size: 33, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    } else {
                        Text(x3Fmt(c.elapsed))
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                    }

                    Text("今天 " + x3Fmt(c.today_sec))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    Text("⏸")
                        .font(.system(size: 28))
                    Text("未在计时")
                        .font(.system(size: 20, weight: .semibold))
                    Text("点「切换」挑一个场景")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Button {
                    showPicker = true
                } label: {
                    Label("切换", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 2)

                if let e = store.error {
                    Text(e)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .sheet(isPresented: $showPicker) {
            ScenePickerView()
                .environmentObject(store)
        }
        .task { await store.refresh() }
    }
}

/// 切换页：只列 16 个收藏场景，每张卡片带「累计 X 小时 XX 分」，点一下就切过去。
struct ScenePickerView: View {
    @EnvironmentObject private var store: X3Store
    @Environment(\.dismiss) private var dismiss

    private var snap: X3Snapshot { store.snap }

    var body: some View {
        NavigationStack {
            List {
                ForEach(snap.scenes) { s in
                    Button {
                        Task {
                            if await store.switchTo(s.id) { dismiss() }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(s.emoji)
                                .font(.system(size: 19))

                            VStack(alignment: .leading, spacing: 0) {
                                Text(s.name)
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                Text("累计 " + x3Fmt(sceneToday(s)))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 0)

                            if snap.current?.scene_id == s.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .disabled(store.busy)
                }

                Section {
                    Button(role: .destructive) {
                        Task {
                            await store.stopTimer()
                            dismiss()
                        }
                    } label: {
                        Text("停止计时")
                    }
                }
            }
            .navigationTitle("切换")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    /// 服务端返回的 today_sec 已经把进行中的那段算进去了（截至抓取时刻）。
    /// 当前场景要补上「抓取到现在」走过的秒数，否则数字会停在抓取那一刻。
    private func sceneToday(_ s: X3Scene) -> Int {
        var sec = s.today_sec
        if snap.current?.scene_id == s.id, snap.now > 0 {
            let delta = Date().timeIntervalSince1970 - (snap.now + (snap.skew ?? 0))
            if delta > 0 { sec += Int(delta) }
        }
        return sec
    }
}
