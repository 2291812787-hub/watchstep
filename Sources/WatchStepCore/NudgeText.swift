import Foundation

/// 通知正文的唯一生成处（纯逻辑，不依赖 WatchKit，可在 Linux 上跑测试）。
///
/// 为什么只留一条：以前「该走了 / 还差 X 步」和兜底预排的「该走走了 / 起身走一走」
/// 是两条不同 id 的通知，几乎同时到达，用户一次抬腕看到两条互相矛盾的消息。
/// 现在全文共用一个 id、一段文案 —— **一条说全**：还差多少步、坐了多久、多久后再催。
enum NudgeText {

    /// 催命正文。所有数字都在这里现算，不在排程时把分钟数写死。
    /// - Parameters:
    ///   - targetSteps: 本轮目标步数
    ///   - steps: 排程时最后读到的累计步数（读不到传 nil）
    ///   - sittingMinutes: 通知**弹出那一刻**距上次走够的分钟数
    ///   - tickMinutes: 再催间隔（分钟）
    ///   - approximate: 预排通知用 true —— 它的步数是排程时的快照，
    ///     弹出时可能已经多走了一些，所以写"约"而不假装精确。
    static func reminder(targetSteps: Int,
                         steps: Int?,
                         sittingMinutes: Int,
                         tickMinutes: Int,
                         approximate: Bool = false) -> String {
        let target = max(1, targetSteps)
        let sit = max(0, sittingMinutes)
        let every = everyText(tickMinutes: tickMinutes)

        guard let s = steps else {
            return "本轮还没走够 \(max(1, target)) 步 · 已坐 \(sit) 分钟，\(every)。"
        }
        // 预排通知进系统之后内容改不了，步数是排程那一刻的快照。
        //
        // 曾经写成「最多还差 N 步」，理由是"步数只增不减，所以实际还差 ≤ N"。
        // 那是错的：判定用的是**滑动窗口**（只看最近 30 分钟），窗口往前挪时
        // 早先那批步数会掉出窗口，实际还差可能比 N 更大 —— 「最多」变成了谎话。
        // 现在如实按快照说，并且每条链通知都会在下一轮 tick 用新快照重排一次
        //（见 NotificationPlanner.replaceChain 里对正文的比较）。
        let remain = max(0, target - s)
        if remain == 0 {
            return "本轮完成 ✓ 已走够 \(target) 步，重新计时。"
        }
        return "本轮还差 \(remain) 步 · 已坐 \(sit) 分钟，\(every)。"
    }

    /// 接力通知的正文（`repeats`，无限重复，**排进去之后一个字都改不了**）。
    ///
    /// 这里绝不能出现步数。以前它写「最多还差 N 步」，而 N 是挂上那一刻算出来的，
    /// 之后你走到 200 步它还是那句 —— 用户看到的就是「一直重复说还差两百」。
    /// 冻结的内容只能放恒成立的话。
    static func relayFrozen(tickMinutes: Int) -> String {
        "到点了 · 每 \(max(1, tickMinutes)) 分钟提醒一次，点开看本轮还差多少"
    }

    /// 预排进系统的那条链，正文只能写**永远不会过期**的话。
    ///
    /// 这是「提醒不准」最主要的来源：通知一旦 add 进系统，正文就冻住了，
    /// 只有 App 恰好醒着才能改。用户 30 分钟里走了 50 步，第 3 分钟那条
    /// 还在说「还差 150 步」—— 因为那句是排程那一刻写的，App 之后没醒。
    ///
    /// 修法不是「想办法改得快一点」（watchOS 根本不保证叫醒我们），
    /// 而是**根本不在冻结的正文里放会变的数字**。
    /// 数字改由「当场算、当场发」的那条实时提醒负责（见 liveProgress）。
    static func frozenNudge(targetSteps: Int, tickMinutes: Int) -> String {
        let target = max(1, targetSteps)
        return "本轮还没走够 \(target) 步 · 起身走约 2 分钟，\(everyText(tickMinutes: tickMinutes))"
    }

    /// 当场算、当场发的那条 —— 步数是**发出去的这一刻**读到的，不是快照。
    ///
    /// 只有这一条允许出现数字。代价是它必须由活着的 App 发出，
    /// 所以只在「刚被 HealthKit 唤醒 / 刚轮询过」的 75 秒内使用。
    static func liveProgress(targetSteps: Int, steps: Int, sittingMinutes: Int) -> String {
        let target = max(1, targetSteps)
        let s = max(0, steps)
        let sit = max(0, sittingMinutes)
        let remain = target - s
        if remain <= 0 { return "本轮完成 ✓ 已走够 \(target) 步，重新计时。" }
        return "本轮还差 \(remain) 步（\(s)/\(target)）· 已坐 \(sit) 分钟"
    }

    /// 「新一轮启动」那条的正文。
    ///
    /// **绝不能带步数**：它是排进去那一刻冻结的，等 30 分钟后弹出时早就不准了。
    /// 步数由服务器那条（扩展现查 CMPedometer）负责 —— 这正是两条的分工。
    ///
    /// 措辞说明（2026-12-24）：这条的语义是**「这一轮窗口到期了，接下来开始提醒」**，
    /// 不是"现在就起来走"。原来写「该起来走走了」，用户在新一轮刚起步时看到会以为
    /// 是在催他，观感很差。改成陈述事实。
    static func kickoff(targetSteps: Int, tickMinutes: Int) -> String {
        "本轮窗口到期 · 接下来每 \(max(1, tickMinutes)) 分钟提醒一次"
    }

    /// kickoff 用的标题。与实时催促那条分开 —— 那条叫「该起身走走了」。
    static let kickoffTitle = "开始新一轮提醒"

    /// "1 分钟后再提醒你一次" / "5 分钟后再提醒你一次"
    static func everyText(tickMinutes: Int) -> String {
        "\(max(1, tickMinutes)) 分钟后再提醒你一次"
    }
}
