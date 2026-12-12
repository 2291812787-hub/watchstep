import Foundation

// MARK: - 配置

enum Config {
    static let endpoint = URL(string: "http://47.102.104.164:8080/meditation-submit")!
    static let token = "A33bR5lQuiHBxlDcfxnnuCrWRle4bXEJ"
    /// 冥想你自己的服务器上「开打坐 Focus」的触发器（握手文件）。
    /// 设置 → 集中模式 → 打坐 → 自定义「开启时间」里选「打开链接」填这个地址。
    static let focusOnURL = URL(string: "https://watch.webchangming.top/med/focus?on=1&k=\(token)")!
    static let focusOffURL = URL(string: "https://watch.webchangming.top/med/focus?off=1&k=\(token)")!
}

// MARK: - 排队的记录

struct Envelope: Codable, Identifiable {
    var id: String { payload.session_id }
    var payload: SubmitPayload
    var createdAt: Date
    var attempts: Int = 0
    var lastError: String?
    var deliveredAt: Date?
}

// MARK: - 本地库

/// 全本地：打坐记录 + 待发队列。服务器只是备份和给 Muse 看的地方，不是唯一副本。
final class Store {
    static let shared = Store()

    private let dir: URL
    private(set) var queue: [Envelope] = []
    private(set) var delivered: [Envelope] = []

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        dir = base.appendingPathComponent("Meditation", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        queue = read("queue.json") ?? []
        delivered = read("delivered.json") ?? []
    }

    private func read<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, _ name: String) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(value) else { return }
        let url = dir.appendingPathComponent(name)
        try? data.write(to: url, options: .atomic)
    }

    var allSessions: [SubmitPayload] {
        (queue.filter { $0.deliveredAt == nil }.map(\.payload) + delivered.map(\.payload))
            .sorted { $0.start_time > $1.start_time }
    }

    func insert(_ p: SubmitPayload) {
        guard !queue.contains(where: { $0.payload.session_id == p.session_id }),
              !delivered.contains(where: { $0.payload.session_id == p.session_id }) else { return }
        queue.append(Envelope(payload: p, createdAt: Date()))
        write(queue, "queue.json")
    }

    func update() {
        write(queue, "queue.json")
        write(delivered, "delivered.json")
    }

    func saveLocally(_ p: SubmitPayload) {
        insert(p)
        update()
    }

    /// 后补样本回来时更新同一条（同 session_id）
    func replace(_ p: SubmitPayload) {
        if let i = queue.firstIndex(where: { $0.payload.session_id == p.session_id }) {
            queue[i].payload = p
            update()
            return
        }
        if let i = delivered.firstIndex(where: { $0.payload.session_id == p.session_id }) {
            delivered[i].payload = p
            // 已经送过的版本需要重发一次，让服务器拿到补全的数
            queue.append(Envelope(payload: p, createdAt: Date()))
            update()
        }
    }
}