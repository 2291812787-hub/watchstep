import Foundation
import HealthKit

// MARK: - 读什么

/// 打坐这一刻能从手表真正拿到的东西。
/// 只读 Apple Watch 自己算的、已落盘的样本：
///   - 安静心率（RestingHeartRate）：手表算的
///   - 心率（HeartRate）：手表端每 5~10 分钟一次；打坐时不一定有
///   - 心率变异性 SDNN：手表测量时算一次
/// 不做的事：不拿心率值反推 RMSSD / LF/HF。没有 RR 间隔就算不出来，
/// 硬凑出来的数是假的（之前的 app 出过 HF 3.0 / RMSSD 2.1 / LF/HF 32.38）。
enum Health {
    static let store = HKHealthStore()

    static let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    static let restingType = HKQuantityType.quantityType(forIdentifier: .restingHeartRate)!
    static let sdnnType = HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN)!

    /// RMSSD 的量纲标识符：iOS 26+ 才出现，且是「从心率推算」的，
    /// 所以用字符串而不是枚举 —— 枚举会让新 SDK 要求 iOS 27 部署目标。
    static let rmssdIdentifier = "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"

    static var rmssdType: HKQuantityType? {
        HKQuantityType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: rmssdIdentifier))
    }

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    // MARK: 授权

    /// HealthKit 不会告诉你「给没给」（隐私设计），返回的其实是「请求已发出」。
    static func requestAuthorization() async -> Bool {
        var types: Set<HKObjectType> = [hrType, restingType, sdnnType]
        if let r = rmssdType { types.insert(r) }
        do {
            try await store.requestAuthorization(toShare: [], read: types)
            return true
        } catch {
            NSLog("Meditation health auth failed: \(error)")
            return false
        }
    }

    // MARK: 样本查询

    struct Values {
        var hrAvg: Int?
        var hrMin: Int?
        var hrMax: Int?
        var hrSamples = 0
        var sdnnMs: Double?
        var sdnnSamples = 0
        var latestSdnnAt: Date?
        var rmssdMs: Double?
    }

    fileprivate static func query(_ type: HKSampleType, _ from: Date, _ to: Date) async -> [HKQuantitySample] {
        let pred = HKQuery.predicateForSamples(withStart: from, end: to, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        return await withCheckedContinuation { (cont: CheckedContinuation<[HKQuantitySample], Never>) in
            let q = HKSampleQuery(sampleType: type, predicate: pred, limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [sort]) { _, list, _ in
                cont.resume(returning: (list as? [HKQuantitySample]) ?? [])
            }
            store.execute(q)
        }
    }

    /// 取一次打坐时段的值。窗口往前多给 2 分钟：SDNN 通常只在打坐前/后拿到。
    static func collect(from start: Date, to end: Date) async -> Values {
        var v = Values()
        let qFrom = start.addingTimeInterval(-120)
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let ms = HKUnit.secondUnit(with: .milli)

        // 心率：优先安静心率（手表算的），没有就用心率本身
        var hr: [(Date, Double)] = []
        for s in await query(restingType, qFrom, end) {
            hr.append((s.startDate, s.quantity.doubleValue(for: bpm)))
        }
        if hr.isEmpty {
            for s in await query(hrType, qFrom, end) {
                hr.append((s.startDate, s.quantity.doubleValue(for: bpm)))
            }
        }
        let vals = hr.map(\.1).filter { $0 > 20 && $0 < 220 }
        if !vals.isEmpty {
            v.hrSamples = vals.count
            v.hrAvg = Int((vals.reduce(0, +) / Double(vals.count)).rounded())
            v.hrMin = Int(vals.min()!.rounded())
            v.hrMax = Int(vals.max()!.rounded())
        }

        let sdnn = await query(sdnnType, qFrom, end)
        if let last = sdnn.last {
            v.sdnnMs = last.quantity.doubleValue(for: ms)
            v.sdnnSamples = sdnn.count
            v.latestSdnnAt = last.startDate
        }

        if let rt = rmssdType {
            let rs = await query(rt, qFrom, end)
            if let last = rs.last { v.rmssdMs = last.quantity.doubleValue(for: ms) }
        }
        return v
    }

    static func latestSdnn(_ days: Int = 30) async -> (Date, Double)? {
        let to = Date(), from = to.addingTimeInterval(-Double(days) * 86400)
        guard let last = await query(sdnnType, from, to).last else { return nil }
        return (last.startDate, last.quantity.doubleValue(for: HKUnit.secondUnit(with: .milli)))
    }

    /// 某类样本在窗口里有多少条（自检用，用来区分「类型存在但一直没数据」）
    static func countSamples(_ type: HKSampleType, from: Date, to: Date) async -> Int {
        await query(type, from, to).count
    }

    static func latestRestingHR(_ days: Int = 14) async -> (Date, Double)? {
        let to = Date(), from = to.addingTimeInterval(-Double(days) * 86400)
        guard let last = await query(restingType, from, to).last else { return nil }
        return (last.startDate, last.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())))
    }
}