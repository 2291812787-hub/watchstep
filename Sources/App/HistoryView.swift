import SwiftUI

// MARK: - 记录

/// 本地记录 + 队列。服务器是备份，不是唯一副本：换手机/删 App 前这里也读得到。
struct HistoryView: View {
    @EnvironmentObject var vm: MeditationVM
    @State private var showQueue = false

    var body: some View {
        NavigationStack {
            List {
                if !pendingItems.isEmpty && showQueue {
                    Section("待重发 \(pendingItems.count) 条") {
                        ForEach(pendingItems, id: \.session_id) { p in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(Fmt.short(Fmt.date(from: p.start_time) ?? Date())) · \(p.duration_sec / 60) 分")
                                    .font(.subheadline)
                                if let e = Store.shared.queue.first(where: { $0.payload.session_id == p.session_id }) {
                                    Text("试了 \(e.attempts) 次 · \(e.lastError ?? "—")")
                                        .font(.caption2).foregroundStyle(Theme.warn)
                                }
                            }
                        }
                    }
                }
                Section("最近") {
                    if vm.history.isEmpty {
                        Text("还没有记录。第一次打坐结束后会出现在这里。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(vm.history, id: \.session_id) { p in
                        NavigationLink {
                            DetailView(p: p)
                        } label: {
                            row(p)
                        }
                    }
                }
            }
            .navigationTitle("打坐记录")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await vm.pushPending() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .refreshable { await vm.boot() }
            .onAppear { vm.refreshPending() }
        }
        .tint(Theme.ink)
        .onChange(of: vm.pending) { _, n in showQueue = n > 0 }
    }

    private var pendingItems: [SubmitPayload] {
        Store.shared.queue.filter { $0.deliveredAt == nil }.map(\.payload)
    }

    private func row(_ p: SubmitPayload) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(Fmt.short(Fmt.date(from: p.start_time) ?? Date()))
                    .font(.subheadline.weight(.medium))
                Text("\(p.duration_sec / 60) 分 · 心率 \(p.hr_avg.map(String.init) ?? "—") · SDNN \(p.sdnn_ms.map { String(format: "%.1f", $0) } ?? "—")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(p.data_quality)/5")
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(p.data_quality >= 4 ? Theme.ink.opacity(0.18) : Theme.warn.opacity(0.18),
                            in: Capsule())
                .foregroundStyle(p.data_quality >= 4 ? Theme.ink : Theme.warn)
        }
    }
}

struct DetailView: View {
    let p: SubmitPayload
    var body: some View {
        List {
            Section("这一段") {
                kv("开始", p.start_time)
                kv("结束", p.end_time)
                kv("时长", "\(p.duration_sec / 60) 分")
                kv("来源设备", p.source_device ?? "—")
            }
            Section("手表真测") {
                kv("平均心率", p.hr_avg.map { "\($0) bpm" } ?? "没拿到")
                kv("最低 / 最高", (p.hr_min != nil && p.hr_max != nil) ? "\(p.hr_min!) / \(p.hr_max!) bpm" : "没拿到")
                kv("SDNN", p.sdnn_ms.map { String(format: "%.1f ms", $0) } ?? "没拿到")
                kv("SDNN 来源", p.sdnn_source)
                kv("RMSSD", p.rmssd_ms.map { String(format: "%.1f ms", $0) } ?? "手表没给")
                kv("数据质量", "\(p.data_quality)/5")
            }
            Section {
                Text("LF/HF 不做。iOS 不把 RR（逐拍间隔）交给第三方，没有间隔就没法真算频域指标；拿心率值硬凑会把 HF 和 RMSSD 压小、比值撑大，看起来好看但是假的。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("打坐详情")
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v).multilineTextAlignment(.trailing)
        }
    }
}