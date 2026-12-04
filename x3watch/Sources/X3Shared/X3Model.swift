import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - 配置

enum X3Cfg {
    static let base = "https://node.taila7234a.ts.net/3x3"
    static let token = "6IciAK9KseHao0dggQfhJA"
    static var watchURL: URL { URL(string: base + "/api/watch?k=" + token)! }
    static var actURL: URL { URL(string: base + "/api/act?k=" + token)! }
}

enum X3Error: LocalizedError {
    case http(Int)
    case decode
    /// 服务端 HTTP 200 但 body 里写了 {"ok": false, "msg": ...}
    case server(String)

    var errorDescription: String? {
        switch self {
        case .http(let c): return "服务返回 \(c)"
        case .decode: return "返回数据看不懂"
        case .server(let m): return m
        }
    }
}

// MARK: - 数据

struct X3Scene: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let short: String
    let emoji: String
    let today_sec: Int
}

struct X3Current: Codable, Hashable {
    let scene_id: String
    let name: String
    let short: String
    let emoji: String
    let start_ms: Double
    let elapsed: Int
    let today_sec: Int
}

struct X3Snapshot: Codable, Hashable {
    let ok: Bool
    let now: Double
    let current: X3Current?
    let today_sec: Int
    let scenes: [X3Scene]
    /// 本机时钟与服务器的差值（秒）：服务器时间戳当 epoch 用时加上它。
    /// 手表时间没校准也不至于把计时起点算歪。
    var skew: Double? = nil

    static let empty = X3Snapshot(ok: false, now: 0, current: nil,
                                  today_sec: 0, scenes: [])

    /// 只换当前场景，其余照旧。用于「点了就立刻变」的乐观更新。
    func withCurrent(_ c: X3Current?) -> X3Snapshot {
        X3Snapshot(ok: true, now: now, current: c,
                   today_sec: today_sec, scenes: scenes, skew: skew)
    }

    static let placeholder = X3Snapshot(
        ok: true, now: 0,
        current: X3Current(scene_id: "p", name: "休闲娱乐", short: "休",
                           emoji: "闲", start_ms: 0, elapsed: 754, today_sec: 754),
        today_sec: 12740,
        scenes: [])

    /// 当前计时的起点（本机时间轴）。给 Text(date, style: .timer) 用，
    /// 它自己一秒一秒往上走，不需要任何刷新、也不耗电。
    var startDate: Date? {
        guard let c = current, c.start_ms > 0 else { return nil }
        return Date(timeIntervalSince1970: c.start_ms / 1000.0 + (skew ?? 0))
    }

    var currentName: String { current?.name ?? "未在计时" }
    var currentEmoji: String { current?.emoji ?? "⏱" }

    func withSkew() -> X3Snapshot {
        var s = self
        s.skew = Date().timeIntervalSince1970 - now
        return s
    }
}

/// 3 小时 12 分 / 32 分
func x3Fmt(_ sec: Int) -> String {
    if sec <= 0 { return "0 分" }
    let h = sec / 3600
    let m = (sec % 3600) / 60
    if h > 0 { return "\(h) 小时 \(m) 分" }
    return "\(m) 分"
}

// MARK: - 本地缓存（复杂功能取不到网时先显示上一次的）

enum X3Cache {
    private static let key = "x3.snapshot.v1"

    static func save(_ s: X3Snapshot) {
        if let d = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }

    static func load() -> X3Snapshot? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(X3Snapshot.self, from: d)
    }
}

// MARK: - 网络

enum X3Api {
    private static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        // 手表刚被点开时网络接口往往还没起来。false 会让第一次请求立刻以
        // 「没有网络」失败，而主界面只在出现时刷新一次 —— 之后就永远停在
        // 缓存上（显示的还是安装那一刻的计时，自己一直走秒）。
        cfg.waitsForConnectivity = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }

    static func snapshot() async throws -> X3Snapshot {
        var req = URLRequest(url: X3Cfg.watchURL)
        req.timeoutInterval = 15
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, resp) = try await makeSession().data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw X3Error.http(code) }
        guard let snap = try? JSONDecoder().decode(X3Snapshot.self, from: data) else {
            throw X3Error.decode
        }
        return snap.withSkew()
    }

    @discardableResult
    static func act(_ body: [String: Any]) async throws -> Data {
        var req = URLRequest(url: X3Cfg.actURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await makeSession().data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw X3Error.http(code) }
        // 关键：失败时服务端照样回 200，只在 body 里写 {"ok": false, "msg": ...}。
        // 原来只判 statusCode，于是「时间在未来」这类拒绝被当成成功 ——
        // 界面先乐观点亮，下一次刷新拿回真实状态，看着就是点一下亮一下再弹回去。
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ok = obj["ok"] as? Bool, ok == false {
            throw X3Error.server((obj["msg"] as? String) ?? "服务端拒绝")
        }
        return data
    }

    static func switchTo(_ sceneId: String) async throws {
        try await act(["op": "switch", "scene_id": sceneId])
    }

    static func stop() async throws {
        try await act(["op": "stop"])
    }
}
