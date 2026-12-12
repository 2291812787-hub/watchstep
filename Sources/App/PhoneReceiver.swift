import Foundation
import WatchConnectivity
import UIKit

// MARK: - 手表 → 手机（手机侧接收）

final class PhoneReceiver: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = PhoneReceiver()
    @Published var received = 0

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessageData data: Data) { accept(data) }
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let b = userInfo["payload"] as? String, let d = Data(base64Encoded: b) { accept(d) }
    }

    private func accept(_ data: Data) {
        guard let p = try? JSONDecoder().decode(SubmitPayload.self, from: data) else { return }
        Task { @MainActor in
            Store.shared.saveLocally(p)
            received += 1
            await Uploader.shared.flush()
        }
    }
}