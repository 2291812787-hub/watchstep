import SwiftUI
import UserNotifications

struct DetailView: View {
    @EnvironmentObject private var model: AppModel
    let item: NotifItem

    private var payload: NotifPayload { item.payload }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let code = OTPDetector.detect(in: payload) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("One-time code").font(.caption2).foregroundStyle(.secondary)
                        Text(OTPDetector.display(code))
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.green.opacity(0.15), in: .rect(cornerRadius: 10))
                }
                Text(payload.a).font(.caption2).foregroundStyle(.secondary)
                Text(payload.t).font(.headline)
                Text(payload.b).font(.body)

                if let actions = payload.x, !actions.isEmpty {
                    ForEach(Array(actions.enumerated()), id: \.offset) { idx, action in
                        if action.r {
                            TextFieldLink(prompt: Text("Reply")) {
                                Label(action.l, systemImage: "text.bubble")
                            } onSubmit: { text in
                                sendAction(idx: idx, label: action.l, text: text.isEmpty ? nil : text)
                            }
                        } else {
                            Button(action.l) { sendAction(idx: idx, label: action.l, text: nil) }
                        }
                    }
                }

                Button("Dismiss", role: .destructive) { dismiss() }

                switch model.sendState {
                case .sending: Text("Sending…").font(.caption2).foregroundStyle(.secondary)
                case .sent: Text("Sent").font(.caption2).foregroundStyle(.green)
                case .queued: Text("Will send when phone connects").font(.caption2).foregroundStyle(.orange)
                case .idle: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear {
            model.sendState = .idle
        }
    }

    // 2026-12-23：这里原来自己 enqueue + 只 flush BLE，完全没走 HTTP，
    // 所以「在 App 详情页点回复」永远发不出去（服务器 0 条 action）。
    // 统一交给 ActionDelivery：先 HTTP 中继，失败再 BLE，失败才标 queued。
    private func sendAction(idx: Int, label: String, text: String?) {
        model.sendState = .sending
        Task {
            let msg = BLEMessage.action(id: payload.i, idx: idx, label: label, text: text)
            let r = await ActionDelivery.send(msg, id: payload.i)
            model.sendState = (r == .queued) ? .queued : .sent
        }
    }

    private func dismiss() {
        model.dismiss(ids: [payload.i])
        Task { await ActionDelivery.send(.dismiss(id: payload.i), id: payload.i) }
    }
}
