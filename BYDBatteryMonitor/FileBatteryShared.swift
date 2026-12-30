import Foundation
import WidgetKit
import ActivityKit

// MARK: - 0. Swift 6 并发安全内存缓存盒（消除主线程 3s 轮询高频读盘，跨进程按修改时间自动刷新）
private nonisolated final class DiskSyncedMemoryCache<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedValue: T?
    private var lastModifiedDate: Date?

    func read(from url: URL?, decode: (Data) -> T?) -> T? {
        guard let url = url else { return nil }
        let fileModDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

        lock.lock()
        if let cached = cachedValue,
           let lastMod = lastModifiedDate,
           let currentMod = fileModDate,
           currentMod == lastMod {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: url),
              let decoded = decode(data) else {
            return nil
        }

        let refreshedModDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? fileModDate
        lock.lock()
        cachedValue = decoded
        lastModifiedDate = refreshedModDate
        lock.unlock()
        return decoded
    }

    func update(value: T, at url: URL?) {
        let modDate = url.flatMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate } ?? Date()
        lock.lock()
        cachedValue = value
        lastModifiedDate = modDate
        lock.unlock()
    }

    func peekMemory() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return cachedValue
    }
}

// MARK: - 1. 国内地图火星坐标纠偏（WGS-84 转 GCJ-02）
nonisolated enum ChinaCoordinateConverter {
    private static let a: Double = 6378245.0
    private static let ee: Double = 0.00669342162296594323

    static func wgs84ToGcj02(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        if isOutOfChina(lat: lat, lon: lon) {
            return (lat, lon)
        }
        var dLat = transformLat(x: lon - 105.0, y: lat - 35.0)
        var dLon = transformLon(x: lon - 105.0, y: lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (lat + dLat, lon + dLon)
    }

    private static func isOutOfChina(lat: Double, lon: Double) -> Bool {
        lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}

// MARK: - 2. 爱车个性化、通勤距离与电价偏好（向后兼容 V1.2~V1.4 JSON）
nonisolated struct VehiclePreferences: Codable, Equatable, Sendable {
    var vehicleNickname: String = "我的爱车"
    var fullChargeRangeKm: Double = 75.0
    var winterTempCompensation: Bool = true
    var lowBatteryWarningPercent: Double = 20.0
    var autoPauseEnabled: Bool = true
    var forgotStopReminderEnabled: Bool = true
    var chargingTailMinutes: Double = 25.0

    // V1.5 新增：智能自学习续航开关、日常通勤往返距离、充电单价
    var useAutoLearnedRange: Bool = true
    var dailyCommuteRoundTripKm: Double = 25.0
    var electricityPricePerKwh: Double = 0.65

    static let `default` = VehiclePreferences()

    init(vehicleNickname: String = "我的爱车",
         fullChargeRangeKm: Double = 75.0,
         winterTempCompensation: Bool = true,
         lowBatteryWarningPercent: Double = 20.0,
         autoPauseEnabled: Bool = true,
         forgotStopReminderEnabled: Bool = true,
         chargingTailMinutes: Double = 25.0,
         useAutoLearnedRange: Bool = true,
         dailyCommuteRoundTripKm: Double = 25.0,
         electricityPricePerKwh: Double = 0.65) {
        self.vehicleNickname = vehicleNickname
        self.fullChargeRangeKm = fullChargeRangeKm
        self.winterTempCompensation = winterTempCompensation
        self.lowBatteryWarningPercent = lowBatteryWarningPercent
        self.autoPauseEnabled = autoPauseEnabled
        self.forgotStopReminderEnabled = forgotStopReminderEnabled
        self.chargingTailMinutes = chargingTailMinutes
        self.useAutoLearnedRange = useAutoLearnedRange
        self.dailyCommuteRoundTripKm = dailyCommuteRoundTripKm
        self.electricityPricePerKwh = electricityPricePerKwh
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vehicleNickname = try c.decodeIfPresent(String.self, forKey: .vehicleNickname) ?? "我的爱车"
        fullChargeRangeKm = try c.decodeIfPresent(Double.self, forKey: .fullChargeRangeKm) ?? 75.0
        winterTempCompensation = try c.decodeIfPresent(Bool.self, forKey: .winterTempCompensation) ?? true
        lowBatteryWarningPercent = try c.decodeIfPresent(Double.self, forKey: .lowBatteryWarningPercent) ?? 20.0
        autoPauseEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoPauseEnabled) ?? true
        forgotStopReminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .forgotStopReminderEnabled) ?? true
        chargingTailMinutes = try c.decodeIfPresent(Double.self, forKey: .chargingTailMinutes) ?? 25.0
        useAutoLearnedRange = try c.decodeIfPresent(Bool.self, forKey: .useAutoLearnedRange) ?? true
        dailyCommuteRoundTripKm = try c.decodeIfPresent(Double.self, forKey: .dailyCommuteRoundTripKm) ?? 25.0
        electricityPricePerKwh = try c.decodeIfPresent(Double.self, forKey: .electricityPricePerKwh) ?? 0.65
    }
}

nonisolated enum VehiclePreferencesStore {
    private static let fileName = "vehicle_preferences.json"
    private static let cache = DiskSyncedMemoryCache<VehiclePreferences>()

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ prefs: VehiclePreferences) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(prefs) else { return }
        try? data.write(to: url, options: .atomic)
        cache.update(value: prefs, at: url)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func load() -> VehiclePreferences {
        cache.read(from: fileURL) { data in
            try? JSONDecoder().decode(VehiclePreferences.self, from: data)
        } ?? .default
    }
}

// MARK: - 3. 磷酸铁锂健康养护与 EWMA 能耗自学习状态（向后兼容旧缓存）
nonisolated struct LiFePO4CareState: Codable, Equatable, Sendable {
    var lastFullChargeDate: Date? = nil
    var learnedAhPerKm: Double? = nil
    var learnedSampleKm: Double = 0.0
    var maxRecordedLoadDeltaMV: Int? = nil

    // V1.5 新增：EWMA 指数加权自学习电耗与常用充电器电流画像
    var ewmaAhPerKm: Double? = nil
    var ewmaWhPerKm: Double? = nil
    var learnedTripCount: Int = 0
    var typicalChargerAmps: Double? = nil

    init(lastFullChargeDate: Date? = nil,
         learnedAhPerKm: Double? = nil,
         learnedSampleKm: Double = 0.0,
         maxRecordedLoadDeltaMV: Int? = nil,
         ewmaAhPerKm: Double? = nil,
         ewmaWhPerKm: Double? = nil,
         learnedTripCount: Int = 0,
         typicalChargerAmps: Double? = nil) {
        self.lastFullChargeDate = lastFullChargeDate
        self.learnedAhPerKm = learnedAhPerKm
        self.learnedSampleKm = learnedSampleKm
        self.maxRecordedLoadDeltaMV = maxRecordedLoadDeltaMV
        self.ewmaAhPerKm = ewmaAhPerKm
        self.ewmaWhPerKm = ewmaWhPerKm
        self.learnedTripCount = learnedTripCount
        self.typicalChargerAmps = typicalChargerAmps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastFullChargeDate = try c.decodeIfPresent(Date.self, forKey: .lastFullChargeDate)
        learnedAhPerKm = try c.decodeIfPresent(Double.self, forKey: .learnedAhPerKm)
        learnedSampleKm = try c.decodeIfPresent(Double.self, forKey: .learnedSampleKm) ?? 0.0
        maxRecordedLoadDeltaMV = try c.decodeIfPresent(Int.self, forKey: .maxRecordedLoadDeltaMV)
        ewmaAhPerKm = try c.decodeIfPresent(Double.self, forKey: .ewmaAhPerKm) ?? learnedAhPerKm
        ewmaWhPerKm = try c.decodeIfPresent(Double.self, forKey: .ewmaWhPerKm)
        learnedTripCount = try c.decodeIfPresent(Int.self, forKey: .learnedTripCount) ?? (learnedSampleKm > 0 ? 1 : 0)
        typicalChargerAmps = try c.decodeIfPresent(Double.self, forKey: .typicalChargerAmps)
    }

    func daysSinceFullCharge(now: Date = Date()) -> Int? {
        guard let last = lastFullChargeDate else { return nil }
        return max(0, Int(now.timeIntervalSince(last) / 86400.0))
    }

    func learnedFullRangeKm(ratedAh: Double) -> Int? {
        guard let rate = (ewmaAhPerKm ?? learnedAhPerKm), rate > 0.05 else { return nil }
        let ah = ratedAh > 1.0 ? ratedAh : 24.0
        return max(15, min(200, Int((ah / rate).rounded())))
    }
}

nonisolated enum LiFePO4CareStore {
    private static let fileName = "lifepo4_care_state.json"
    private static let cache = DiskSyncedMemoryCache<LiFePO4CareState>()

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func load() -> LiFePO4CareState {
        cache.read(from: fileURL) { data in
            try? JSONDecoder().decode(LiFePO4CareState.self, from: data)
        } ?? LiFePO4CareState()
    }

    static func save(_ state: LiFePO4CareState) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
        cache.update(value: state, at: url)
    }
}

// MARK: - 4. V1.5 EWMA 智能续航预测模型与计算引擎（主程序与 Widget 共享）
nonisolated enum RangeConfidenceLevel: String, Codable, Equatable, Sendable {
    case high = "高"
    case medium = "中"
    case low = "低"
}

nonisolated struct RangePredictionResult: Codable, Equatable, Sendable {
    let expectedKm: Int                     // 日常通勤基准预测续航
    let conservativeKm: Int                 // 满把急加速/逆风/载人保守下限
    let ecoKm: Int                          // 经济匀速慢骑上限
    let estimatedRideMinutes: Int           // 按近期均速预计可骑时长（分钟）
    let basisWhPerKm: Double                // 当前生效能耗基准 (Wh/km)
    let basisAhPerKm: Double                // 当前生效安时基准 (Ah/km)
    let tempFactor: Double                  // 电芯温度修正系数 (0.70 ~ 1.00)
    let isUsingLearnedModel: Bool           // 是否已融合实测能耗
    let confidenceLevel: RangeConfidenceLevel
    let confidenceReason: String

    // 通勤往返够用性评估
    let commuteDistanceKm: Double
    let estimatedAfterCommuteSOC: Double?   // 完成往返通勤后的预计剩余电量 (%)
    let isCommuteSufficient: Bool
    let commuteSummaryText: String
}

nonisolated enum RangePredictionEngine {
    static func predict(snapshot: BatterySnapshot,
                        prefs: VehiclePreferences = VehiclePreferencesStore.load(),
                        care: LiFePO4CareState = LiFePO4CareStore.load(),
                        referenceAvgSpeedKmh: Double = 22.0) -> RangePredictionResult {
        let effectiveRatedAh = snapshot.ratedAh > 1.0 ? snapshot.ratedAh : 24.0
        let nominalV = snapshot.nominalPlatformVoltage
        let manualFullKm = max(prefs.fullChargeRangeKm, 15.0)
        let manualAhPerKm = effectiveRatedAh / manualFullKm

        // 1) 融合用户基准与 EWMA 实测能耗（样本满 20km 后完全信任实测 EWMA，小样本期平滑过渡防跳变）
        var activeAhPerKm = manualAhPerKm
        var usingLearned = false
        if prefs.useAutoLearnedRange,
           let learnedAh = (care.ewmaAhPerKm ?? care.learnedAhPerKm),
           (0.10...0.95).contains(learnedAh),
           care.learnedSampleKm >= 1.0 {
            let weight = min(1.0, max(0.30, care.learnedSampleKm / 20.0))
            activeAhPerKm = manualAhPerKm * (1.0 - weight) + learnedAh * weight
            usingLearned = true
        }
        let activeWhPerKm = activeAhPerKm * nominalV

        // 2) 磷酸铁锂连续电芯温度折算曲线（20°C 以上 1.0；0~20°C 线性折算至 0.80；零下折算至 0.72）
        var tempFactor = 1.0
        if prefs.winterTempCompensation {
            let t = snapshot.cellTempC
            if t >= 20.0 {
                tempFactor = 1.0
            } else if t >= 0.0 {
                tempFactor = 0.80 + (t / 20.0) * 0.20
            } else {
                tempFactor = max(0.70, 0.80 + (t / 10.0) * 0.08)
            }
        }

        // 3) 评估可信度等级（综合实测样本里程与距上次满充校准天数）
        let uncalibratedDays = care.daysSinceFullCharge()
        let confidence: RangeConfidenceLevel
        let reason: String

        if let days = uncalibratedDays, days > 22 {
            confidence = .low
            reason = "已 \(days) 天未满充校准，铁锂库仑计可能存在漂移"
        } else if usingLearned && care.learnedSampleKm >= 15.0 && (uncalibratedDays ?? 0) <= 22 {
            confidence = .high
            reason = String(format: "基于 %.0f km 实测电耗 (%.1f Wh/km) 动态校准", care.learnedSampleKm, activeWhPerKm)
        } else if usingLearned {
            confidence = .medium
            reason = String(format: "已融合 %.1f km 实测样本，继续骑行将更精准", care.learnedSampleKm)
        } else {
            confidence = .low
            reason = "按预设满电 \(Int(manualFullKm))km 估算，带电骑行后自动学习"
        }

        // 4) 计算三场景续航与置信区间（可信度越低，上下限区间越宽以提示不确定性）
        let rawExpectedKm = max(0.0, (snapshot.remainingAh / max(activeAhPerKm, 0.05)) * tempFactor)
        let lowSpread: Double = (confidence == .high) ? 0.88 : (confidence == .medium ? 0.84 : 0.79)
        let highSpread: Double = (confidence == .high) ? 1.12 : (confidence == .medium ? 1.14 : 1.17)

        let expectedKm = Int(rawExpectedKm.rounded())
        let conservativeKm = max(0, Int((rawExpectedKm * lowSpread).rounded()))
        let ecoKm = max(expectedKm, Int((rawExpectedKm * highSpread).rounded()))

        // 5) 预计可骑行时长
        let clampedSpeed = min(max(referenceAvgSpeedKmh > 5.0 ? referenceAvgSpeedKmh : 22.0, 14.0), 35.0)
        let rideMinutes = max(0, Int(((rawExpectedKm / clampedSpeed) * 60.0).rounded()))

        // 6) 日常通勤往返余电评估
        let commuteKm = max(0.0, prefs.dailyCommuteRoundTripKm)
        var afterCommuteSOC: Double? = nil
        var sufficient = true
        var commuteText = "未设置日常通勤距离"

        if commuteKm >= 1.0 {
            let neededAh = (commuteKm * activeAhPerKm) / max(tempFactor, 0.5)
            let neededSOC = (neededAh / effectiveRatedAh) * 100.0
            let currentSOC = snapshot.socExact ?? ((snapshot.remainingAh / effectiveRatedAh) * 100.0)
            let remainSOC = currentSOC - neededSOC
            afterCommuteSOC = max(-99.0, min(100.0, remainSOC))

            if remainSOC >= prefs.lowBatteryWarningPercent {
                sufficient = true
                commuteText = String(format: "往返 %.0fkm 充裕 · 预计返程余电 %.0f%%", commuteKm, remainSOC)
            } else if remainSOC >= 6.0 {
                sufficient = true
                commuteText = String(format: "往返 %.0fkm 偏紧 · 预计余电仅 %.0f%%，建议补电", commuteKm, remainSOC)
            } else {
                sufficient = false
                commuteText = String(format: "当前电量不足以支撑 %.0fkm 往返，请先充电", commuteKm)
            }
        }

        return RangePredictionResult(
            expectedKm: expectedKm,
            conservativeKm: conservativeKm,
            ecoKm: ecoKm,
            estimatedRideMinutes: rideMinutes,
            basisWhPerKm: activeWhPerKm,
            basisAhPerKm: activeAhPerKm,
            tempFactor: tempFactor,
            isUsingLearnedModel: usingLearned,
            confidenceLevel: confidence,
            confidenceReason: reason,
            commuteDistanceKm: commuteKm,
            estimatedAfterCommuteSOC: afterCommuteSOC,
            isCommuteSufficient: sufficient,
            commuteSummaryText: commuteText
        )
    }

    /// 吸收单次有效带电骑行样本，按指数加权移动平均 (EWMA, alpha=0.32) 平滑更新真实电耗
    static func ingestValidRideSample(distanceKm: Double, consumedAh: Double, nominalVoltage: Double) {
        guard distanceKm >= 1.0, consumedAh >= 0.10 else { return }
        let sampleAhPerKm = consumedAh / distanceKm
        guard (0.12...0.85).contains(sampleAhPerKm) else { return }

        var care = LiFePO4CareStore.load()
        let alpha = 0.32
        if let prev = (care.ewmaAhPerKm ?? care.learnedAhPerKm), (0.12...0.85).contains(prev) {
            let updated = prev * (1.0 - alpha) + sampleAhPerKm * alpha
            care.ewmaAhPerKm = updated
            care.learnedAhPerKm = updated
            care.ewmaWhPerKm = updated * nominalVoltage
        } else {
            care.ewmaAhPerKm = sampleAhPerKm
            care.learnedAhPerKm = sampleAhPerKm
            care.ewmaWhPerKm = sampleAhPerKm * nominalVoltage
        }
        care.learnedSampleKm += distanceKm
        care.learnedTripCount += 1
        LiFePO4CareStore.save(care)
    }
}

// MARK: - 5. 离线推算充电会话与灵动岛 (Live Activity) 属性契约
nonisolated struct ActiveChargingSession: Codable, Equatable, Sendable {
    let vehicleName: String
    let ratedAh: Double
    var anchorSOC: Double
    var anchorRemainingAh: Double
    var anchorDate: Date
    var estimatedFullDate: Date
    var chargingAmps: Double
    var chargingWatts: Double
    var cellTempC: Double
    var isLiveBLE: Bool

    func projectedSOC(at now: Date = Date()) -> Double {
        if isLiveBLE { return anchorSOC }
        let totalSpan = estimatedFullDate.timeIntervalSince(anchorDate)
        guard totalSpan > 30 else { return min(100.0, anchorSOC) }
        let elapsed = max(0, now.timeIntervalSince(anchorDate))
        let progress = min(max(elapsed / totalSpan, 0.0), 1.0)
        return min(100.0, anchorSOC + (100.0 - anchorSOC) * progress)
    }

    func remainingMinutes(at now: Date = Date()) -> Int {
        max(0, Int(ceil(estimatedFullDate.timeIntervalSince(now) / 60.0)))
    }

    static func compute(from snap: BatterySnapshot, prefs: VehiclePreferences) -> ActiveChargingSession? {
        guard snap.currentAmps > 0.25 else { return nil }
        let rated = snap.ratedAh > 1.0 ? snap.ratedAh : 24.0
        let soc = snap.socExact ?? min(100.0, (snap.remainingAh / rated) * 100.0)
        let deficitAh = max(0.0, rated - snap.remainingAh)

        let ccHours = deficitAh / max(snap.currentAmps, 0.35)
        let tailScale = soc >= 90.0 ? max(0.15, (100.0 - soc) / 10.0) : 1.0
        let tailSeconds = max(5.0, prefs.chargingTailMinutes) * 60.0 * tailScale
        let totalSeconds = max(120.0, ccHours * 3600.0 + tailSeconds)

        let now = Date()
        return ActiveChargingSession(
            vehicleName: snap.displayTitle(prefs: prefs),
            ratedAh: rated,
            anchorSOC: soc,
            anchorRemainingAh: snap.remainingAh,
            anchorDate: now,
            estimatedFullDate: now.addingTimeInterval(totalSeconds),
            chargingAmps: snap.currentAmps,
            chargingWatts: snap.powerWatts,
            cellTempC: snap.cellTempC,
            isLiveBLE: true
        )
    }
}

nonisolated enum ActiveChargingStore {
    private static let fileName = "active_charging_session.json"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ session: ActiveChargingSession) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(session) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> ActiveChargingSession? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let session = try? JSONDecoder().decode(ActiveChargingSession.self, from: data) else {
            return nil
        }
        if Date().timeIntervalSince(session.estimatedFullDate) > 7200 {
            clear()
            return nil
        }
        return session
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

nonisolated struct ChargingActivityAttributes: ActivityAttributes, Sendable {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var anchorSOC: Double
        var anchorDate: Date
        var estimatedFullDate: Date
        var chargingWatts: Double
        var chargingAmps: Double
        var cellTempC: Double
        var isLiveBLE: Bool
    }

    var vehicleName: String
    var ratedAh: Double
}

// MARK: - 6. 数据新鲜度分级与电池 BMS 快照契约
nonisolated enum SnapshotFreshness: Equatable, Sendable {
    case live           // 蓝牙实时在线 (<15s)
    case recent         // 刚刚同步 (<5min)
    case warmCache      // 近期缓存 (5~15min)
    case offlineCache   // 停车缓存 (15min~24h)
    case expiredCache   // 陈旧缓存 (>24h，提示注意自放电)

    var badgeText: String {
        switch self {
        case .live: return "实时在线"
        case .recent: return "刚刚同步"
        case .warmCache: return "近期缓存"
        case .offlineCache: return "停车缓存"
        case .expiredCache: return "陈旧缓存"
        }
    }

    var isStaleForDisplay: Bool {
        self == .offlineCache || self == .expiredCache
    }
}

nonisolated struct BatterySnapshot: Codable, Equatable, Sendable {
    let deviceId: String
    let deviceName: String
    let batterySN: String?

    let socExact: Double?
    let socPercent: Int?
    let sohPercent: Double?
    let totalVoltage: Double
    let currentAmps: Double
    let remainingAh: Double
    let ratedAh: Double
    let cellTempC: Double
    let mosTempC: Double
    let maxCellVoltage: Double?
    let minCellVoltage: Double?
    let hasHardwareFault: Bool

    var cycleCount: Int?
    var cellCount: Int?
    var cellVoltages: [Double?]?

    // V1.5 新增：保留 bytes[4..<12] 原始 8 字节十六进制故障码（全 0 时为 nil）
    var rawFaultHex: String? = nil

    let timestamp: Date

    // --- 物理派生与统计计算属性（明确区分于 BMS 原始寄存器值） ---
    var powerWatts: Double { abs(totalVoltage * currentAmps) }

    var effectiveCellCount: Int {
        if let c = cellCount, c >= 4 { return c }
        if let list = cellVoltages, list.count >= 4 { return list.count }
        return 15
    }

    /// 磷酸铁锂标称电压平台（15 串 × 3.2V = 48.0V）
    var nominalPlatformVoltage: Double {
        Double(effectiveCellCount) * 3.2
    }

    /// 剩余可用能量估算 (Wh)
    var remainingEnergyWh: Double {
        remainingAh * nominalPlatformVoltage
    }

    /// 额定总能量估算 (Wh)
    var ratedEnergyWh: Double {
        (ratedAh > 1.0 ? ratedAh : 24.0) * nominalPlatformVoltage
    }

    /// 当前充放电倍率 (C-Rate)
    var currentCRate: Double {
        let rated = ratedAh > 1.0 ? ratedAh : 24.0
        return abs(currentAmps) / rated
    }

    var isSubZeroChargingHazard: Bool {
        currentAmps > 0.25 && cellTempC <= 1.0
    }

    var isNearFullCharge: Bool {
        (socExact ?? 0) >= 98.0 || (maxCellVoltage ?? 0) >= 3.55
    }

    var cellDeltaMV: Int? {
        guard let maxV = maxCellVoltage, let minV = minCellVoltage else { return nil }
        return Int(((maxV - minV) * 1000.0).rounded())
    }

    var chargeStateText: String {
        if currentAmps > 0.25 { return "充电中" }
        if currentAmps < -0.25 { return "放电中" }
        return "静置中"
    }

    var friendlyStateText: String {
        if currentAmps > 0.25 { return "正在充电" }
        if currentAmps < -0.25 { return "动力输出中" }
        return "待机静置"
    }

    func freshness(isConnected: Bool, now: Date = Date()) -> SnapshotFreshness {
        let age = max(0, now.timeIntervalSince(timestamp))
        if isConnected && age < 15 { return .live }
        if age < 300 { return .recent }
        if age < 900 { return .warmCache }
        if age < 86400 { return .offlineCache }
        return .expiredCache
    }

    func displayTitle(prefs: VehiclePreferences) -> String {
        let trimmed = prefs.vehicleNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deviceName : trimmed
    }

    func estimatedRangeKm(ahPerKm: Double = 0.32) -> Int {
        guard ahPerKm > 0 else { return 0 }
        return Int((remainingAh / ahPerKm).rounded())
    }

    /// 委托给 V1.5 EWMA 智能续航引擎返回基准预测公里数
    func smartEstimatedRangeKm(prefs: VehiclePreferences) -> Int {
        RangePredictionEngine.predict(
            snapshot: self,
            prefs: prefs,
            care: LiFePO4CareStore.load()
        ).expectedKm
    }

    static var sampleFromRealCapture: BatterySnapshot {
        BatterySnapshot(
            deviceId: "SIMULATOR-FD9Y0449",
            deviceName: "FD9Y0449",
            batterySN: "R017739B24G9YA304499",
            socExact: 76.5,
            socPercent: 77,
            sohPercent: 100.0,
            totalVoltage: 49.85,
            currentAmps: 0.00,
            remainingAh: 18.36,
            ratedAh: 24.0,
            cellTempC: 18.5,
            mosTempC: 19.2,
            maxCellVoltage: 3.324,
            minCellVoltage: 3.322,
            hasHardwareFault: false,
            cycleCount: 14,
            cellCount: 15,
            cellVoltages: [
                3.324, 3.323, 3.323, 3.324, 3.323,
                3.322, 3.324, 3.323, 3.323, 3.324,
                3.323, 3.323, 3.324, 3.323, 3.323
            ],
            rawFaultHex: nil,
            timestamp: Date()
        )
    }
}

// MARK: - 7. 骑行与室外温度桌面共享摘要
nonisolated struct RideWidgetSummary: Codable, Equatable, Sendable {
    let outdoorTempC: Double?
    let weatherText: String?
    let isRiding: Bool
    let currentSpeedKmh: Double
    let currentTripKm: Double
    let totalOdometerKm: Double
    let allTimeMaxSpeedKmh: Double
    let lastAvgSpeedKmh: Double
    let allTimeClimbMeters: Double
    let updatedAt: Date

    static var sample: RideWidgetSummary {
        RideWidgetSummary(
            outdoorTempC: 16.5,
            weatherText: "晴",
            isRiding: false,
            currentSpeedKmh: 0.0,
            currentTripKm: 6.42,
            totalOdometerKm: 128.6,
            allTimeMaxSpeedKmh: 34.8,
            lastAvgSpeedKmh: 21.5,
            allTimeClimbMeters: 312,
            updatedAt: Date()
        )
    }
}

// MARK: - 8. 实车校准解码器（保留原 F403 偏移量，新增原始故障字节提取）
nonisolated enum YadiCalibratedDecoder {
    static func decode(bytes: [UInt8],
                       deviceId: String,
                       deviceName: String,
                       batterySN: String? = nil,
                       previousSnapshot: BatterySnapshot? = nil) -> BatterySnapshot? {
        guard bytes.count == 60 || bytes.count == 124 else { return nil }

        let rawTotalV = readU16LE(bytes, 20)
        guard (1...20000).contains(rawTotalV) else { return nil }
        let totalVoltage = Double(rawTotalV) / 100.0

        let currentAmps = Double(readI16LE(bytes, 24)) / 100.0
        let cellTempC = Double(readI16LE(bytes, 28)) / 10.0
        let mosTempC = Double(readI16LE(bytes, 32)) / 10.0

        let rawMaxCell = readU16LE(bytes, 34)
        let rawMinCell = readU16LE(bytes, 36)
        let maxCellV = (1...6000).contains(rawMaxCell) ? Double(rawMaxCell) / 1000.0 : nil
        let minCellV = (1...6000).contains(rawMinCell) ? Double(rawMinCell) / 1000.0 : nil

        let rawSOC = readU16LE(bytes, 48)
        let socExact: Double? = rawSOC <= 1000 ? Double(rawSOC) / 10.0 : nil
        let socPercent = socExact.map { Int($0.rounded()) }

        let rawSOH = readU16LE(bytes, 50)
        let sohPercent: Double? = (1...1000).contains(rawSOH) ? Double(rawSOH) / 10.0 : nil

        let remainingAh = Double(readU32LE(bytes, 52)) / 1000.0
        let ratedAh = Double(readU32LE(bytes, 56)) / 1000.0

        let faultBytes = Array(bytes[4..<12])
        let hasFault = faultBytes.contains { $0 != 0 }
        let rawFaultHex: String? = hasFault ? faultBytes.map { String(format: "%02X", $0) }.joined() : nil

        var cycleCount = previousSnapshot?.cycleCount
        var cellCount = previousSnapshot?.cellCount
        var cellVoltages = previousSnapshot?.cellVoltages

        if bytes.count == 124 {
            let count = Int(bytes[63])
            guard (1...24).contains(count), 68 + 2 * count <= bytes.count else { return nil }
            cellCount = count
            cycleCount = Int(readU16LE(bytes, 60))

            var cells: [Double?] = []
            cells.reserveCapacity(count)
            for i in 0..<count {
                let rawMV = readU16LE(bytes, 68 + 2 * i)
                cells.append((1...6000).contains(rawMV) ? Double(rawMV) / 1000.0 : nil)
            }
            cellVoltages = cells
        }

        return BatterySnapshot(
            deviceId: deviceId,
            deviceName: deviceName,
            batterySN: batterySN ?? previousSnapshot?.batterySN,
            socExact: socExact,
            socPercent: socPercent,
            sohPercent: sohPercent,
            totalVoltage: totalVoltage,
            currentAmps: currentAmps,
            remainingAh: remainingAh,
            ratedAh: ratedAh,
            cellTempC: cellTempC,
            mosTempC: mosTempC,
            maxCellVoltage: maxCellV,
            minCellVoltage: minCellV,
            hasHardwareFault: hasFault,
            cycleCount: cycleCount,
            cellCount: cellCount,
            cellVoltages: cellVoltages,
            rawFaultHex: rawFaultHex,
            timestamp: Date()
        )
    }

    private static func readU16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readI16LE(_ b: [UInt8], _ o: Int) -> Int16 {
        Int16(bitPattern: readU16LE(b, o))
    }

    private static func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}

// MARK: - 9. App Group 统一存储目录与零阻塞缓存管理
nonisolated enum SharedSnapshotStore {
    static let appGroupID = "group.com.bydtool.bydbattery"
    private static let fileName = "latest_snapshot.json"
    private static let lastReloadKey = "last_widget_reload_ts"
    private static let cache = DiskSyncedMemoryCache<BatterySnapshot>()

    static var isAppGroupActive: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    static func containerDirectory() -> URL? {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return groupURL
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    /// V1.5 统一结构化业务数据子目录（充电账本、异常档案、健康采样统一存放于此，便于整包备份）
    static func appDataDirectory() -> URL? {
        guard let base = containerDirectory()?.appendingPathComponent("AppData", isDirectory: true) else {
            return nil
        }
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }

    private static var fileURL: URL? {
        containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ snapshot: BatterySnapshot, forceReloadWidget: Bool = false) {
        let previous = cache.peekMemory() ?? load()
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
        cache.update(value: snapshot, at: url)

        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let lastReload = defaults.double(forKey: lastReloadKey)
        let now = Date().timeIntervalSince1970

        let stateChanged = (previous == nil)
            || (previous?.socPercent != snapshot.socPercent)
            || (previous?.chargeStateText != snapshot.chargeStateText)
            || (previous?.hasHardwareFault != snapshot.hasHardwareFault)

        if forceReloadWidget || stateChanged || (now - lastReload) >= 30 {
            defaults.set(now, forKey: lastReloadKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func load() -> BatterySnapshot? {
        cache.read(from: fileURL) { data in
            try? JSONDecoder().decode(BatterySnapshot.self, from: data)
        }
    }
}

nonisolated enum SharedRideStore {
    private static let fileName = "latest_ride_summary.json"
    private static let lastRideReloadKey = "last_ride_widget_reload_ts"
    private static let cache = DiskSyncedMemoryCache<RideWidgetSummary>()

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ summary: RideWidgetSummary, forceReloadWidget: Bool = false) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(summary) else { return }
        try? data.write(to: url, options: .atomic)
        cache.update(value: summary, at: url)

        let defaults = UserDefaults(suiteName: SharedSnapshotStore.appGroupID) ?? .standard
        let lastReload = defaults.double(forKey: lastRideReloadKey)
        let now = Date().timeIntervalSince1970

        if forceReloadWidget || (now - lastReload) >= 45 {
            defaults.set(now, forKey: lastRideReloadKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func load() -> RideWidgetSummary? {
        cache.read(from: fileURL) { data in
            try? JSONDecoder().decode(RideWidgetSummary.self, from: data)
        }
    }
}
