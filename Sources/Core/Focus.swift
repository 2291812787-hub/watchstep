import Foundation
import UIKit
import SwiftUI

// MARK: - 握手信号（免打扰）

/// iOS 不开放「开关免打扰」。可用的三条路，按可靠性从高到低：
///   A. 服务器握手文件 + 用户自己的快捷指令自动化（打开链接 → 开集中模式）—— 用这个
///   B. 直接调 `shortcuts://run-shortcut?name=` —— 打坐时手机可能在锁屏，失败率高，当兜底
///   C. 打坐期间一个本地通知都不发 —— 始终生效，能压掉「非免打扰但会叮咚」的情况
///
/// 开：打坐开始时 POST /med/focus?on=1 ；关：结束时 POST ?off=1。
/// 用户侧的快捷指令条件是「打开链接包含 /med/focus?on」，所以不需要传参数。
enum FocusSignal {
    struct State { var on: Date?, off: Date? }
    private static let key = "med.focus.last"

    static var last: State {
        let d = UserDefaults.standard
        return State(on: d.object(forKey: key + ".on") as? Date,
                     off: d.object(forKey: key + ".off") as? Date)
    }

    static func fire(on: Bool) async -> Bool {
        var req = URLRequest(url: on ? Config.focusOnURL : Config.focusOffURL)
        req.timeoutInterval = 8
        req.httpMethod = "GET"
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                UserDefaults.standard.set(Date(), forKey: key + (on ? ".on" : ".off"))
                return true
            }
            NSLog("focus signal HTTP \(code)")
        } catch {
            NSLog("focus signal failed: \(error)")
        }
        await runShortcut(on: on)
        return false
    }

    /// 兜底：用手机的快捷指令直接跑（用户可能建了「开始打坐」「结束打坐」两条）。
    @MainActor
    static func runShortcut(on: Bool) async {
        let names = on
            ? (UserDefaults.standard.string(forKey: "med.shortcut.on") ?? "开始打坐")
            : (UserDefaults.standard.string(forKey: "med.shortcut.off") ?? "结束打坐")
        let enc = names.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? names
        guard let url = URL(string: "shortcuts://run-shortcut?name=\(enc)") else { return }
        guard await UIApplication.shared.canOpenURL(url) else { return }
        await UIApplication.shared.open(url)
    }
}