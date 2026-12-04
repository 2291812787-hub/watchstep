import SwiftUI

/// iOS 壳：只做容器，让手表 App 有宿主可被签名安装。
/// 打开它看到的是一句提示 —— 所有逻辑都在手表上。
@main
struct X3ShellApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "timer")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                Text("3×3 计时")
                    .font(.title2.bold())
                Text("全部在手表上。\n打开手表上的「3×3计时」，或直接用表盘复杂功能。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
        }
    }
}
