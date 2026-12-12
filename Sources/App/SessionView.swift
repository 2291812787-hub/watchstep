import SwiftUI

// MARK: - 打坐主界面

struct SessionFlowView: View {
    @EnvironmentObject var vm: MeditationVM
    @State private var confirming = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            switch vm.phase {
            case .idle: idle
            case .meditating: running
            case .finished(let s): ResultView(session: s) { vm.dismissResult() }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isRunning)
    }

    private var isRunning: Bool {
        if case .meditating = vm.phase { return true }
        return false
    }

    // MARK: 待机

    private var idle: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            VStack(spacing: 18) {
                Image(systemName: "figure.mind.and.body")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(Theme.ink)
                Text("打坐")
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                Text("只记手表真测的数：心率 + SDNN")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            VStack(alignment: .leading, spacing: 10) {
                StatusLine(ok: vm.healthOK, title: "健康数据",
                           detail: vm.healthOK ? "已读心率 / 安静心率 / SDNN" : "没读上，去 设置→健康→数据访问 打开")
                StatusLine(ok: vm.pending == 0, title: "服务器备份",
                           detail: vm.pending == 0 ? "都发完了" : "\(vm.pending) 条排队中，点一下重发", tappable: vm.pending > 0) {
                    Task { await vm.pushPending() }
                }
                StatusLine(ok: true, title: "免打扰联动",
                           detail: "开始即发握手信号；需要一次性配快捷指令自动化（设置里有步骤）")
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))

            Text(vm.sdnnNote)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.top, 12)
                .padding(.horizontal, 8)

            Spacer()

            Button {
                Task { await vm.start() }
            } label: {
                Text("开始打坐")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(Theme.ink, in: Capsule())
                    .foregroundStyle(Theme.bg)
            }
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 22)
    }

    // MARK: 计时

    private var running: some View {
        VStack(spacing: 0) {
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(Fmt.clock(vm.timer.elapsed))
                    .font(.system(size: 84, weight: .thin, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            Text(vm.timer.isPaused ? "已暂停" : "把手表戴好，别管它")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 6)

            if vm.focusLive {
                Label("已通知免打扰", systemImage: "moon.zzz.fill")
                    .font(.caption).foregroundStyle(Theme.ink).padding(.top, 14)
            }
            Spacer()

            HStack(spacing: 14) {
                Button {
                    if vm.timer.isPaused { vm.resume() } else { vm.pause() }
                } label: {
                    Text(vm.timer.isPaused ? "继续" : "暂停")
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(Theme.card, in: Capsule())
                }
                Button {
                    confirming = true
                } label: {
                    Text("结束")
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(Theme.ink, in: Capsule())
                        .foregroundStyle(Theme.bg)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 24)
        .confirmationDialog("结束这次打坐？", isPresented: $confirming) {
            Button("结束并记录", role: .destructive) { Task { await vm.stop() } }
            Button("继续打坐", role: .cancel) {}
        } message: {
            Text("结束后会读这 \(Fmt.clock(vm.timer.elapsed)) 的心率与 SDNN，并立刻发给 Muse。")
        }
    }
}

struct StatusLine: View {
    let ok: Bool
    let title: String
    let detail: String
    var tappable = false
    var tap: (() -> Void)? = nil

    var body: some View {
        Button {
            tap?()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ok ? Theme.ink : Theme.warn)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.white)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .disabled(tap == nil)
    }
}

// MARK: - 结束后的数据卡

struct ResultView: View {
    let session: Session
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            VStack(spacing: 6) {
                Text("完成了").font(.system(size: 26, weight: .semibold, design: .rounded))
                Text("\(Fmt.short(session.start)) · \(session.durationText)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                BigCard(title: "心率", value: session.hrText,
                        sub: session.hrMin.flatMap { mn in session.hrMax.map { "\(mn)–\($0)" } } ?? "—")
                BigCard(title: "SDNN", value: session.sdnnText ?? "没拿到",
                        sub: session.sdnnSource, warn: session.sdnnSource != "时域")
            }
            .padding(.top, 22)

            VStack(spacing: 8) {
                Row(k: "数据质量", v: "\(session.dataQuality)/5")
                Row(k: "说明", v: session.qualityNote)
                if let r = session.rmssdMs { Row(k: "RMSSD", v: String(format: "%.1f ms（手表给的）", r)) }
                Row(k: "来源", v: session.sourceDevice ?? "—")
                Row(k: "LF/HF", v: "没有 RR 间隔，算不出来 → 不做")
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 14)

            Spacer()
            Button(action: onDone) {
                Text("好了").frame(maxWidth: .infinity).padding(.vertical, 16)
                    .background(Theme.ink, in: Capsule()).foregroundStyle(Theme.bg)
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 24)
    }

    struct Row: View {
        let k: String, v: String
        var body: some View {
            HStack(alignment: .top) {
                Text(k).font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                Text(v).font(.caption).foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct BigCard: View {
    let title: String, value: String, sub: String
    var warn = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(warn ? Theme.warn : .white)
            Text(sub).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}