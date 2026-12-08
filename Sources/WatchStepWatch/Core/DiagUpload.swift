import Foundation

/// 自检上报：把「这一版在表上到底能不能干活」直接推给服务器。
///
/// 为什么需要它：装到手表上之后界面根本看不见，网络通不通、APNs 注册成没成、
/// 失败的原因是什么，全靠猜。这里在几个关键节点各发一行 JSON，
/// 服务器落在 watchsteps/diag.jsonl，一眼就能看出卡在哪一步。
/// 上报绝不能影响主流程：失败就当没发生。
enum DiagUpload {

    private static let endpoint = URL(string: "https://watch.webchangming.top/diag")!
    private static let token = "c7bb1f13a7b29c53e81836d66a6afded"

    static func ping(_ event: String, extra: [String: Any] = [:]) {
        var body: [String: Any] = [
            "event": event,
            "ver": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
            "device": "watch",
            "at": ISO8601DateFormatter().string(from: Date()),
            "ifaces": NetLog.ifaces(),
        ]
        for (k, v) in extra { body[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Watch-Token")
        req.httpBody = data

        NetGateway.shared.fetch(req, lane: .upload, delays: [0, 3]) { _, resp, err in
            let code = resp?.statusCode ?? -1
            NetLog.mark("DIAG \(event) \(code)" + (err == nil ? "" : " err"))
        }
    }
}
