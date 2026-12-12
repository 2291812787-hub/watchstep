import SwiftUI
import UIKit

// MARK: - 当前打坐的状态机

@MainActor
final class MeditationVM: ObservableObject {
    enum Phase { case idle, meditating, finished(Session) }

    @Published var phase: Phase = .idle
    @Published var focusLive = false
    @Published var healthOK = false
    @Published var uploadLog: [String] = []
    @Published var sdnnNote = "还没查"
    @Published var pending = 0
    @Published var history: [SubmitPayload] = []

    let timer = SessionTimer.shared

    // MARK: 开机

    func boot() async {
        refreshPending()
        history = Store.shared.allSessions.prefix(30).map { $0 }
        if Health.isAvailable {
            healthOK = await Health.requestAuthorization()
        }
        async let sdnn = Health.latestSdnn(30)
        async let hr = Health.latestRestingHR(14)
        if let (d, v) = await sdnn {
            let h = await hr
            sdnnNote = String(format: "手表上次给 SDNN：%@ %.1f ms", Fmt.short(d), v)
                + (h.map { String(format: "　安静心率 %@ %.0f", Fmt.short($0.0), $0.1) } ?? "")
        } else {
            sdnnNote = "最近 30 天没有 SDNN 样本 —— 表必须在手上、开了「心率变异性」"
        }
        // 每次打开先补发（用户说的「下次打开重发」）
        await pushPending()
    }

    func refreshPending() {
        pending = Store.shared.queue.filter { $0.deliveredAt == nil }.count
    }

    // MARK: 开始 / 结束

    func start() async {
        phase = .meditating
        focusLive = false
        await timer.begin()
        await FocusSignal.fire(on: true)
        await SilentCenter.shared.begin()
        focusLive = FocusSignal.last.on != nil
        // 开始前顺手把积压的发掉（一般一秒内就回来）
        Task { await pushPending(silent: true) }
    }

    func pause() { timer.pause() }
    func resume() { timer.resume() }

    func stop() async {
        let session = await timer.finish()
        SilentCenter.shared.end()
        await FocusSignal.fire(on: false)
        Store.shared.saveLocally(session.payload)
        phase = .finished(session)
        refreshPending()
        await pushPending()
    }

    func dismissResult() {
        phase = .idle
        history = Store.shared.allSessions.prefix(30).map { $0 }
    }

    // MARK: 上传

    func pushPending(silent: Bool = false) async {
        let lines = await Uploader.shared.flush(each: { env in
            await self.backfill(env.payload)
        })
        if !lines.isEmpty || !silent { uploadLog = lines + uploadLog.filter { !lines.contains($0) } }
        WatchSync.refresh()
        refreshPending()
        history = Store.shared.allSessions.prefix(30).map { $0 }
    }

    /// 后补的样本：打坐结束那一刻手表可能还没把这段的心率落盘，
    /// 几个小时/几天后才补上来。重发时把「同一个 session_id」的记录带上新数据，Muse 合并时覆盖。
    private func backfill(_ p: SubmitPayload) async {
        guard let st = Fmt.date(from: p.start_time),
              let en = Fmt.date(from: p.end_time) else { return }
        let v = await Health.collect(from: st, to: en)
        guard v.sdnnMs != nil || v.hrAvg != nil else { return }
        var updated = p
        if let a = v.hrAvg { updated.hr_avg = a }
        if let mn = v.hrMin { updated.hr_min = mn }
        if let mx = v.hrMax { updated.hr_max = mx }
        if let s = v.sdnnMs, p.sdnn_ms == nil || p.sdnn_source != "时域" {
            updated.sdnn_ms = s
            updated.sdnn_source = "时域"
            updated.data_quality = max(p.data_quality, 4)
        }
        if let r = v.rmssdMs { updated.rmssd_ms = r }
        if updated.hr_avg != p.hr_avg || updated.sdnn_ms != p.sdnn_ms {
            Store.shared.replace(updated)
        }
    }
}