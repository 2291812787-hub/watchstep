import SwiftUI

// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject var vm: MeditationVM
    @AppStorage("med.shortcut.on") private var onShortcut = "开始打坐"
    @AppStorage("med.shortcut.off") private var offShortcut = "结束打坐"
    @State private var healthStatus = "…"
    @State private var showGuide = false

    var body: some View {
        NavigationStack {
            List {
                Section("服务器备份") {
                    LabeledContent("地址", value: "47.102.104.164:8080")
                        .font(.footnote)
                    LabeledContent("排队", value: "\(vm.pending) 条")
                    Button("立刻重发") { Task { await vm.pushPending() } }
                    if !vm.uploadLog.isEmpty {
                        ForEach(vm.uploadLog.prefix(6), id: \.self) { l in
                            Text(l).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button("打开并请求健康权限") {
                        Task {
                            _ = await Health.requestAuthorization()
                            vm.healthOK = Health.isAvailable
                        }
                    }
                    Text(vm.sdnnNote).font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("健康数据")
                } footer: {
                    Text("系统不告诉 App「批没批」，如果一直读不到数，去「设置 → 健康 → 数据访问与设备 → 打坐」里打开 心率、安静心率、心率变异性。手表要在手上戴够时间才会出 SDNN。")
                }

                Section {
                    NavigationLink("自检（数据到底有没有）") { SelfCheckView() }
                }

                Section {
                    Button("免打扰联动怎么配") { showGuide = true }
                } header: {
                    Text("免打扰")
                } footer: {
                    Text("iOS 没有开免打扰的 API。走的是：打坐开始时 App 敲一下你服务器的握手地址 → 你的快捷指令自动化看到「打开链接包含 /med/focus?on」就开「打坐」集中模式。")
                }

                Section("快捷指令兜底（可选）") {
                    TextField("开始时跑哪条（默认 开始打坐）", text: $onShortcut)
                    TextField("结束时跑哪条（默认 结束打坐）", text: $offShortcut)
                    Text("只在握手信号没发出去时用。打坐时手机常常锁屏，`shortcuts://` 不保证能跑起来。")
                        .font(.caption2).foregroundStyle(.secondary)
                }

                Section("关于这套数") {
                    Text("只用手表自己算的 SDNN。RMSSD 只有系统真给（iOS 26+ 的 RMSSD 类型）才发，读不到就是 null，不硬凑。LF/HF 不做。")
                        .font(.footnote)
                    Text("每次打坐结束立刻发；发不出去就排队，下次打开或下次打坐结束重发。同一条重复发无害，Muse 合并时按 session_id 去重。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showGuide) { FocusGuide() }
        }
        .tint(Theme.ink)
    }
}

struct FocusGuide: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("下面的步骤只在手机上做一次。做完了，以后每次打坐都自动开关。")
                        .font(.footnote)
                }
                step(1, "打开「快捷指令」App → 底部「自动化」→ 右上角 ➕")
                step(2, "选「打开链接」→ 填：\nhttps://watch.webchangming.top/med/focus?on=1\n（Muse 那边会给你一个带口令的完整地址）")
                step(3, "下一步：选「立即运行」，关掉「运行前询问」；再点「添加操作」→ 搜「集中模式」→ 「设定集中模式」→ 选「打坐」→ 打开状态 → 完成")
                step(4, "再建一条：链接末尾改成 ?off=1 ，操作选「关闭 打坐 集中模式」；并在同一条里加一个「等待 5 秒」放在前面")
                Section("为什么要等 5 秒") {
                    Text("iOS 在处理「打开链接」这条自动化时，如果你正在 App 里，系统会短暂回到主屏。打坐结束时加几秒等待，让你回到 App 看到结算卡再切回来。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("不想用自动化时") {
                    Text("打坐期间 App 保证一条本地通知都不发（有这段代码），所以至少不会因为它自己来消息打扰。别的 App 的推送只能靠集中模式压。")
                        .font(.footnote)
                }
            }
            .navigationTitle("免打扰联动")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关") { dismiss() } } }
        }
        .tint(Theme.ink)
    }

    private func step(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.caption.bold()).frame(width: 20, height: 20)
                .background(Theme.ink.opacity(0.2), in: Circle()).foregroundStyle(Theme.ink)
            Text(t).font(.callout)
        }
        .padding(.vertical, 2)
    }
}