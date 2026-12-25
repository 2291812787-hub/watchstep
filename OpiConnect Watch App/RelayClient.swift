import Foundation

enum RelayClient {
    /// 供日志打印，确认编译进包里的地址到底是什么。
    static var debugURL: String { baseURL.isEmpty ? "<EMPTY!>" : baseURL }

    private static var baseURL: String {
        (Bundle.main.object(forInfoDictionaryKey: "OpiRelayURL") as? String ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func post(_ route: String, _ body: [String: Any]) async throws {
        guard let url = URL(string: baseURL + route) else { throw CocoaError(.coderInvalidValue) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "OpiRelay", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? ""])
        }
    }

    static func register(pairId: String, secret: String, token: String) async throws {
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        try await post("/v1/register", [
            "pairId": pairId,
            "secret": secret,
            "token": token,
            "env": env,
        ])
    }

    static func unregister(pairId: String, secret: String) async throws {
        try await post("/v1/unregister", [
            "pairId": pairId,
            "secret": secret,
        ])
    }

    /// 把「点按钮 / 写回复 / 划掉」送回服务器，由手机取回执行。
    /// 2026-12-14：watchOS 没有从通知动作里直接建立 BLE 的可靠路径，
    /// 所以这条路是回复能不能送达的唯一保证（蜂窝或经 iPhone 转发）。
    /// - Returns: true 表示服务器确认收下（手机下次轮询会取走）。
    static func sendAction(pairId: String, secret: String, id: String, cipher: String) async -> Bool {
        do {
            try await post("/v1/push", [
                "pairId": pairId,
                "secret": secret,
                "kind": "action",
                "id": id,
                "c": cipher,
            ])
            return true
        } catch {
            NSLog("[opi] sendAction failed: \(error.localizedDescription)")
            return false
        }
    }
}