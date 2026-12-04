import WidgetKit
import SwiftUI

// MARK: - 设计要点（别随手改回去）
//
// 1. 计时用 Text(_, style: .timer) 交给系统画。秒是系统自己走的，
//    不唤醒扩展、不占快照预算 —— 所以「计时一直在走」和「15 分钟才刷新」
//    这两件事可以同时成立，互不冲突。
// 2. 时间线只给一条，下次刷新放在 15 分钟后。用户明确说过被动刷新 15 分钟够用。
//    高频刷新烧光 watchOS 给的每日额度后会退化成系统固定节奏，反而更糟。
// 3. 数据取不到就退回本地上次缓存，绝不显示 0，也绝不显示错误文字 ——
//    表盘上的报错比数字旧更让人难受。

struct X3Entry: TimelineEntry {
    let date: Date
    let snap: X3Snapshot
    let failed: Bool
}

struct X3Provider: TimelineProvider {
    func placeholder(in context: Context) -> X3Entry {
        X3Entry(date: Date(), snap: .placeholder, failed: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (X3Entry) -> Void) {
        completion(X3Entry(date: Date(), snap: X3Cache.load() ?? .placeholder, failed: false))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<X3Entry>) -> Void) {
        Task {
            let cached = X3Cache.load() ?? .empty
            var entry = X3Entry(date: Date(), snap: cached, failed: true)
            if let fresh = try? await X3Api.snapshot() {
                X3Cache.save(fresh)
                entry = X3Entry(date: Date(), snap: fresh, failed: false)
            }
            let next = Date().addingTimeInterval(15 * 60)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }
}

// MARK: - 槽位视图

struct X3WidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    var entry: X3Entry

    private var snap: X3Snapshot { entry.snap }

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                rectangular
            case .accessoryCircular:
                circular
            case .accessoryInline:
                inline
            case .accessoryCorner:
                corner
            default:
                rectangular
            }
        }
        .x3ContainerBackground()
    }

    // 大槽：名字 + 计时 + 今天累计
    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                Text(snap.currentEmoji)
                    .font(.system(size: 15))
                Text(snap.currentName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            if let start = snap.startDate {
                Text(start, style: .timer)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .widgetAccentable()
            } else {
                Text("未在计时")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
            }

            Text("今天 " + x3Fmt(snap.current?.today_sec ?? 0))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // 小圆槽：首字 + 当前分钟数
    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: -1) {
                Text(snap.current?.short ?? "闲")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                Text(minuteText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.6)
            }
        }
    }

    // 单行：名字 + 计时
    private var inline: some View {
        Group {
            if let start = snap.startDate {
                Text("\(snap.currentEmoji) \(snap.currentName) ")
                + Text(start, style: .timer)
            } else {
                Text("\(snap.currentEmoji) 未在计时")
            }
        }
    }

    // 角标：短字 + 分钟
    private var corner: some View {
        Text(minuteText)
            .font(.system(size: 14, weight: .bold, design: .rounded))
            .monospacedDigit()
            .widgetCurvesContent()
            .widgetLabel {
                Text("\(snap.current?.short ?? "闲") · \(snap.currentName)")
            }
    }

    /// 已进行的分钟数（不是秒 —— 小槽塞不下秒，且没必要）。
    private var minuteText: String {
        let sec: Int
        if let start = snap.startDate {
            sec = max(0, Int(Date().timeIntervalSince(start)))
        } else {
            sec = 0
        }
        if sec >= 3600 { return "\(sec / 3600)h" }
        return "\(sec / 60)m"
    }
}

private extension View {
    @ViewBuilder
    func x3ContainerBackground() -> some View {
        if #available(watchOS 10.0, *) {
            self.containerBackground(for: .widget) { Color.clear }
        } else {
            self
        }
    }
}

// MARK: - 注册

@main
struct X3WidgetBundle: WidgetBundle {
    var body: some Widget {
        X3Complication()
    }
}

struct X3Complication: Widget {
    let kind = "X3Complication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: X3Provider()) { entry in
            X3WidgetEntryView(entry: entry)
        }
        .configurationDisplayName("3×3 计时")
        .description("显示正在计时的场景和已经过去的时间。")
        .supportedFamilies([
            .accessoryRectangular,
            .accessoryCircular,
            .accessoryInline,
            .accessoryCorner,
        ])
    }
}
