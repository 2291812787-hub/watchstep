import SwiftUI
import WatchKit

// MARK: - 手表端

/// 手表上做的事：开/停打坐（顺便打开心率采样 + 回传）, 看时长。
/// 数据合并、上传都在 iPhone 上做 —— 手表不用配服务器地址，也不用在手表上输口令。
@main
struct MeditationWatchApp: App {
    @StateObject private var vm = WatchVM()
    var body: some Scene {
        WindowGroup {
            WatchRoot().environmentObject(vm)
        }
    }
}

@MainActor
final class WatchVM: ObservableObject {
    enum Phase { case idle, running, done }
    @Published var phase: Phase = .idle
    @Published var result: Session?
    @Published var healthOK = false
    let timer = SessionTimer.shared

    func boot() async {
        if Health.isAvailable { healthOK = await Health.requestAuthorization() }
    }

    func start() async {
        phase = .running
        await timer.begin()
    }

    func stop() async {
        let s = await timer.finish()
        // 先落盘，再试送手机。送不到不丢，下次连上再发。
        Store.shared.saveLocally(s.payload)
        _ = WCSessionShim.send(s.payload)
        result = s
        phase = .done
        WKInterfaceDevice.current().play(.success)
    }

    func reset() { phase = .idle; result = nil }
}

struct WatchRoot: View {
    @EnvironmentObject var vm: WatchVM

    var body: some View {
        Group {
            switch vm.phase {
            case .idle:
                VStack(spacing: 8) {
                    Text("打坐").font(.headline)
                    Text("手放腿上，别动").font(.caption2).foregroundStyle(.secondary)
                    Button {
                        Task { await vm.start() }
                    } label: {
                        Text("开始").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
                .padding(.horizontal, 8)
                .task { await vm.boot() }
            case .running:
                VStack(spacing: 6) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(Fmt.clock(vm.timer.elapsed))
                            .font(.system(size: 40, weight: .thin, design: .rounded))
                            .monospacedDigit()
                    }
                    Text(vm.timer.isPaused ? "已暂停" : "保持安静")
                        .font(.caption2).foregroundStyle(.secondary)
                    Button {
                        if vm.timer.isPaused { vm.resume() } else { vm.pause() }
                    } label: { Text(vm.timer.isPaused ? "继续" : "暂停") }
                        .tint(.gray)
                    Button {
                        Task { await vm.stop() }
                    } label: { Text("结束") }
                        .tint(.indigo)
                }
            case .done:
                VStack(spacing: 4) {
                    Text("完成").font(.headline)
                    if let r = vm.result {
                        Text("心率 \(r.hrText)").font(.caption2)
                        Text("SDNN \(r.sdnnText ?? "没拿到")").font(.caption2)
                        Text("\(r.dataQuality)/5").font(.caption2).foregroundStyle(.secondary)
                    }
                    Button { vm.reset() } label: { Text("好") }
                }
            }
        }
    }
}