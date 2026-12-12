import Foundation

// MARK: - 发到 Muse 的服务器

/// 策略：
///   1. 打坐一结束立刻发。
///   2. 失败（没网/超时/5xx）就留在队列里，下次打开 App、下次打坐结束、每次打坐前都重发。
///   3. 401/400 是「这条根本不会被收」——不重试，标成拒绝，留证据但不堵队列。
///   同一条重发多次无害：session_id 固定，Muse 合并时去重。
final class Uploader {
    static let shared = Uploader(store: .shared)
    private let store: Store
    private var running = false

    init(store: Store) { self.store = store }

    @MainActor
    @discardableResult
    func flush() async -> [String] { await flush(each: nil) }

    @MainActor
    @discardableResult
    func flush(each: ((Envelope) async -> Void)?) async -> [String] {
        guard !running else { return [] }
        running = true
        defer { running = false }
        var results: [String] = []
        // 打坐记录和后补的样本都按时间顺序发，Muse 那边合并顺序更自然
        // 先把要发的取出来；发送过程中各条可能被后补样本改写，发下一个时重新取最新值
        let ids = store.queue.filter { $0.deliveredAt == nil }.map(\.payload.session_id)
        for id in ids {
            guard let idx = store.queue.firstIndex(where: { $0.payload.session_id == id }) else { continue }
            var env = store.queue[idx]
            if let each { await each(env) }
            env.attempts += 1
            do {
                let resp = try await post(env.payload)
                env.deliveredAt = Date()
                env.lastError = nil
                store.queue.remove(at: idx)
                store.delivered.append(env)
                store.update()
                results.append("✅ \(Fmt.short(date(env.payload.start_time))) 已存 \(resp)（第 \(env.attempts) 次）")
            } catch let e as SubmitError where e.permanent {
                env.lastError = e.description
                store.queue[idx] = env
                store.update()
                results.append("⛔️ \(Fmt.short(date(env.payload.start_time))) 被拒：\(e.description)")
            } catch {
                env.lastError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                store.queue[idx] = env
                store.update()
                results.append("⏳ \(Fmt.short(date(env.payload.start_time))) 暂未发出：\(env.lastError!)")
            }
        }
        return results
    }

    private func date(_ s: String) -> Date { Fmt.date(from: s) ?? Date() }

    /// 自检用：发一条标记为「自检」的记录，看服务器到底回什么
    func probe(_ p: SubmitPayload) async throws -> String { try await post(p) }

    private func post(_ p: SubmitPayload) async throws -> String {
        var req = URLRequest(url: Config.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.token, forHTTPHeaderField: "X-Meditation-Token")
        let enc = JSONEncoder()
        enc.outputFormatting = []
        req.httpBody = try enc.encode(p)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        switch code {
        case 200...299:
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let stored = obj["stored"] as? String {
                return stored
            }
            return body.isEmpty ? "ok" : body
        case 401:
            throw SubmitError("401 口令不对", permanent: true)
        case 400:
            throw SubmitError("400 数据格式不对：\(body)", permanent: true)
        default:
            throw SubmitError("HTTP \(code) \(body.prefix(120))", permanent: false)
        }
    }
}

struct SubmitError: LocalizedError, CustomStringConvertible {
    let message: String
    let permanent: Bool
    init(_ m: String, permanent: Bool) { self.message = m; self.permanent = permanent }
    var errorDescription: String? { message }
    var description: String { message }
}
