import WidgetKit
import SwiftUI

// Complications for Wanxin (docs/PROTOCOL.md widget kinds). All data comes from
// SharedStore files in the app group — no BLE or keychain access needed.

@main
struct OpiConnectWidgets: WidgetBundle {
    var body: some Widget {
        BatteryWidget()
    }
}

private let store = SharedStore()

// The app ships English-only resources, so Bundle/Locale.current would stay English;
// follow the watch's preferred language directly for widget text and date formats.
private let preferredLanguage = Locale.preferredLanguages.first ?? "en"
private let widgetLocale = Locale(identifier: preferredLanguage)
private enum UILang { case en, zhHans, zhHant }
private let uiLang: UILang = {
    guard preferredLanguage.hasPrefix("zh") else { return .en }
    let traditional = ["Hant", "TW", "HK", "MO"].contains { preferredLanguage.contains($0) }
    return traditional ? .zhHant : .zhHans
}()

// English, Simplified Chinese, Traditional Chinese (defaults to Simplified).
private func L(_ en: String, _ hans: String, _ hant: String? = nil) -> String {
    switch uiLang {
    case .en: return en
    case .zhHans: return hans
    case .zhHant: return hant ?? hans
    }
}


// MARK: - Battery

struct BatteryEntry: TimelineEntry {
    let date: Date
    let status: PhoneStatus?
}

struct BatteryProvider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryEntry {
        BatteryEntry(date: Date(), status: PhoneStatus(bt: 76, bc: false, at: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryEntry) -> Void) {
        completion(BatteryEntry(date: Date(), status: store.status()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryEntry>) -> Void) {
        let now = Date()
        let entry = BatteryEntry(date: now, status: store.status())
        completion(Timeline(entries: [entry], policy: .after(now.addingTimeInterval(3600))))
    }
}

struct BatteryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "opi.battery", provider: BatteryProvider()) { entry in
            BatteryView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "wanxin://home"))
        }
        .configurationDisplayName(Text(L("Phone battery", "手机电量", "手機電量")))
        .description(Text(L("Battery level of the paired phone.", "已配对手机的电量。", "已配對手機的電量。")))
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

private struct BatteryView: View {
    @Environment(\.widgetFamily) var family
    let entry: BatteryEntry

    private var stale: Bool {
        guard let at = entry.status?.at else { return false }
        return Date().timeIntervalSince(at) > 6 * 3600
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Gauge(value: Double(max(0, entry.status?.bt ?? 0)) / 100) {
                    Image(systemName: "iphone")
                } currentValueLabel: {
                    if let s = entry.status {
                        HStack(spacing: 1) {
                            Text("\(s.bt)").font(.system(.body, design: .rounded))
                            if s.bc { Image(systemName: "bolt.fill").font(.system(size: 8)) }
                        }
                    } else {
                        Text("—")
                    }
                }
                .gaugeStyle(.accessoryCircular)
            case .accessoryInline:
                if let s = entry.status {
                    Text(verbatim: "\(L("Phone", "手机", "手機")) \(s.bt)%\(s.bc ? " ⚡" : "")")
                } else {
                    Text(verbatim: "\(L("Phone", "手机", "手機")) —")
                }
            case .accessoryCorner:
                if let s = entry.status {
                    Text("\(s.bt)%").widgetLabel { Image(systemName: s.bc ? "bolt.fill" : "iphone") }
                } else {
                    Image(systemName: "iphone").widgetLabel { Text(L("Phone", "手机", "手機")) }
                }
            default: // rectangular
                if let s = entry.status {
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(L("Phone", "手机", "手機")) \(s.bt)%\(s.bc ? L(" · charging", " · 充电中", " · 充電中") : "")")
                            .font(.headline)
                        Group {
                            if uiLang == .en { Text("Updated \(s.at, style: .relative) ago") }
                            else { Text("\(s.at, style: .relative)前更新") }
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Text(L("Phone battery —", "手机电量 —", "手機電量 —"))
                }
            }
        }
        .opacity(stale ? 0.5 : 1)
        .environment(\.locale, widgetLocale)
    }
}
