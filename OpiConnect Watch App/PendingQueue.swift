import Foundation

// Watch -> phone messages (dismiss/action) persisted in app-group defaults so they
// survive app termination and can be flushed over BLE or during background refresh.
//
// 2026-12-15：改成「按 id 索引」+ 带时间戳。
// 原来的实现只存裸 Data，没法做两件事：
//   ① 判断某条是不是过期（回复有时效性，过期的发出去反而误导）
//   ② 重发时按 id 去重（同一动作重试多次只会执行一次）
final class PendingQueue {

    static let shared = PendingQueue()

    struct Item: Codable {
        let id: String
        let at: Date
        let data: Data
        var message: BLEMessage? { BLEMessage.decode(data) }
    }

    private let key = "opi.pending.v2"
    private let legacyKey = "opi.pending"
    private(set) var items: [Item] = []

    private init() {
        load()
    }

    var count: Int { items.count }

    /// 入队。同一个 id 已存在时不重复加（重试场景）。
    func enqueue(_ message: BLEMessage, id: String) {
        guard let data = try? message.encode() else { return }
        if items.contains(where: { $0.id == id }) { return }
        items.append(Item(id: id, at: Date(), data: data))
        save()
    }

    /// 兼容旧调用（没有 id 时用内容哈希当 id）
    func enqueue(_ message: BLEMessage) {
        guard let data = try? message.encode() else { return }
        enqueue(message, id: "h" + String(data.hashValue))
    }

    func remove(id: String) {
        let before = items.count
        items.removeAll { $0.id == id }
        if items.count != before { save() }
    }

    func removeMessage(_ message: BLEMessage) {
        guard let data = try? message.encode() else { return }
        items.removeAll { $0.data == data }
        save()
    }

    func removeFirst() {
        guard !items.isEmpty else { return }
        items.removeFirst()
        save()
    }

    func clear() {
        items.removeAll()
        save()
    }

    // MARK: 补发支持

    /// 指定时间窗口内的待发项（用于重试）。
    func due(olderThan: Date?, newerThan: Date?) -> [Item] {
        items.filter { it in
            if let olderThan, it.at >= olderThan { return false }
            if let newerThan, it.at < newerThan { return false }
            return true
        }
    }

    /// 丢掉超过有效期的。回复有时效，过期的发出去会让人误解。
    @discardableResult
    func dropExpired(olderThan cutoff: Date) -> Int {
        let before = items.count
        items.removeAll { $0.at < cutoff }
        if items.count != before { save() }
        return before - items.count
    }

    private func load() {
        let d = UserDefaults.appGroup
        if let raw = d.data(forKey: key),
           let list = try? JSONDecoder().decode([Item].self, from: raw) {
            items = list
        } else if let legacy = d.array(forKey: legacyKey) as? [Data] {
            // 迁移旧格式：没有时间戳，按「刚入队」处理，避免老消息被立刻丢弃
            items = legacy.compactMap { data in
                guard let m = BLEMessage.decode(data) else { return nil }
                return Item(id: "legacy" + String(data.hashValue), at: Date(), data: data)
            }
            save()
            d.removeObject(forKey: legacyKey)
        }
    }

    private func save() {
        let d = UserDefaults.appGroup
        if let raw = try? JSONEncoder().encode(items) {
            d.set(raw, forKey: key)
        }
    }
}