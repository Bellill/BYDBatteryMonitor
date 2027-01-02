import Foundation
import WidgetKit
import ActivityKit
import AppIntents

// MARK: - 0. Swift 6 并发安全内存缓存盒（消除主线程 3s 轮询高频读盘，跨进程按修改时间自动刷新）
private nonisolated final class DiskSyncedMemoryCache<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedValue: T?
    private var lastModifiedDate: Date?

    func read(from url: URL?, decode: (Data) -> T?) -> T? {
        guard let url = url else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            clear()
            return nil
        }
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

    func clear() {
        lock.lock()
        cachedValue = nil
        lastModifiedDate = nil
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

// MARK: - 2. 全局通用偏好设置（向后兼容 V1.2~V1.5 JSON）
nonisolated struct VehiclePreferences: Codable, Equatable, Sendable {
    var vehicleNickname: String = "我的爱车"
    var fullChargeRangeKm: Double = 75.0
    var winterTempCompensation: Bool = true
    var lowBatteryWarningPercent: Double = 20.0
    var autoPauseEnabled: Bool = true
    var forgotStopReminderEnabled: Bool = true
    var chargingTailMinutes: Double = 25.0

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
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cache.update(value: prefs, at: url)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func load() -> VehiclePreferences {
        cache.read(from: fileURL) { data in
            try? JSONDecoder().decode(VehiclePreferences.self, from: data)
        } ?? .default
    }
}

// MARK: - 3. 磷酸铁锂健康养护与 EWMA 能耗自学习状态
nonisolated struct LiFePO4CareState: Codable, Equatable, Sendable {
    var lastFullChargeDate: Date? = nil
    var learnedAhPerKm: Double? = nil
    var learnedSampleKm: Double = 0.0
    var maxRecordedLoadDeltaMV: Int? = nil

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
        let ah = (ratedAh > 1.0 && ratedAh <= 1000.0) ? ratedAh : 24.0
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
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cache.update(value: state, at: url)
    }
}

// MARK: - 3B. V1.6 多电池独立档案模型与存储库（按蓝牙 deviceId 严格隔离配置、能耗与养护状态）
nonisolated struct BatteryDeviceProfile: Codable, Identifiable, Equatable, Sendable {
    var id: String { deviceId }

    let deviceId: String
    var bleRawName: String
    var customNickname: String
    var batterySN: String?
    var ratedAh: Double
    var cellCount: Int
    var fullChargeRangeKm: Double
    var dailyCommuteRoundTripKm: Double
    var careState: LiFePO4CareState
    var lastConnectedAt: Date

    var validRatedAh: Double? {
        (ratedAh > 1.0 && ratedAh <= 1000.0 && !ratedAh.isNaN) ? ratedAh : nil
    }

    var displayName: String {
        let trimmed = customNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? bleRawName : trimmed
    }

    var shortIdentifierText: String {
        if let sn = batterySN, sn.count >= 6 {
            return "SN尾号 \(sn.suffix(6))"
        }
        return String(deviceId.prefix(8))
    }

    func effectivePreferences(base: VehiclePreferences) -> VehiclePreferences {
        var copy = base
        copy.vehicleNickname = displayName
        copy.fullChargeRangeKm = fullChargeRangeKm
        copy.dailyCommuteRoundTripKm = dailyCommuteRoundTripKm
        return copy
    }
}

nonisolated enum BatteryProfileStore {
    private static let fileName = "battery_profiles_v16.json"
    private static let cache = DiskSyncedMemoryCache<[BatteryDeviceProfile]>()

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func loadAll() -> [BatteryDeviceProfile] {
        if let list = cache.read(from: fileURL, decode: { data in
            try? JSONDecoder().decode([BatteryDeviceProfile].self, from: data)
        }) {
            return list.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
        }

        if let legacySnap = SharedSnapshotStore.loadLatestRaw() {
            let prefs = VehiclePreferencesStore.load()
            let legacyCare = LiFePO4CareStore.load()
            let migrated = BatteryDeviceProfile(
                deviceId: legacySnap.deviceId,
                bleRawName: legacySnap.deviceName,
                customNickname: prefs.vehicleNickname,
                batterySN: legacySnap.batterySN,
                ratedAh: legacySnap.validRatedAh ?? 24.0,
                cellCount: legacySnap.effectiveCellCount,
                fullChargeRangeKm: prefs.fullChargeRangeKm,
                dailyCommuteRoundTripKm: prefs.dailyCommuteRoundTripKm,
                careState: legacyCare,
                lastConnectedAt: legacySnap.timestamp
            )
            saveAll([migrated], reloadWidget: false)
            return [migrated]
        }
        return []
    }

    static func saveAll(_ profiles: [BatteryDeviceProfile], reloadWidget: Bool = false) {
        let sorted = profiles.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(sorted) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cache.update(value: sorted, at: url)
        if reloadWidget {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func profile(for deviceId: String?) -> BatteryDeviceProfile? {
        guard let deviceId = deviceId, !deviceId.isEmpty else { return nil }
        return loadAll().first { $0.deviceId == deviceId }
    }

    @discardableResult
    static func ensureProfile(for snapshot: BatterySnapshot,
                              defaultPrefs: VehiclePreferences = VehiclePreferencesStore.load()) -> BatteryDeviceProfile {
        var all = loadAll()
        if let idx = all.firstIndex(where: { $0.deviceId == snapshot.deviceId }) {
            var item = all[idx]
            let prevCopy = item
            if !snapshot.deviceName.isEmpty { item.bleRawName = snapshot.deviceName }
            if let sn = snapshot.batterySN, !sn.isEmpty { item.batterySN = sn }
            if let validAh = snapshot.validRatedAh { item.ratedAh = validAh }
            item.cellCount = snapshot.effectiveCellCount
            if snapshot.timestamp > item.lastConnectedAt {
                item.lastConnectedAt = snapshot.timestamp
            }
            all[idx] = item
            if prevCopy.bleRawName != item.bleRawName
                || prevCopy.batterySN != item.batterySN
                || prevCopy.ratedAh != item.ratedAh
                || prevCopy.cellCount != item.cellCount
                || snapshot.timestamp.timeIntervalSince(prevCopy.lastConnectedAt) >= 60 {
                saveAll(all, reloadWidget: false)
            }
            return item
        } else {
            let isFirstEverBattery = all.isEmpty
            let initialNickname = isFirstEverBattery ? defaultPrefs.vehicleNickname : snapshot.deviceName
            let initialCare = isFirstEverBattery ? LiFePO4CareStore.load() : LiFePO4CareState()

            let created = BatteryDeviceProfile(
                deviceId: snapshot.deviceId,
                bleRawName: snapshot.deviceName,
                customNickname: initialNickname,
                batterySN: snapshot.batterySN,
                ratedAh: snapshot.validRatedAh ?? 24.0,
                cellCount: snapshot.effectiveCellCount,
                fullChargeRangeKm: defaultPrefs.fullChargeRangeKm,
                dailyCommuteRoundTripKm: defaultPrefs.dailyCommuteRoundTripKm,
                careState: initialCare,
                lastConnectedAt: snapshot.timestamp
            )
            all.insert(created, at: 0)
            saveAll(all, reloadWidget: true)
            return created
        }
    }

    static func updateProfile(_ updated: BatteryDeviceProfile, reloadWidget: Bool = true) {
        var all = loadAll()
        if let idx = all.firstIndex(where: { $0.deviceId == updated.deviceId }) {
            all[idx] = updated
        } else {
            all.append(updated)
        }
        saveAll(all, reloadWidget: reloadWidget)

        if updated.deviceId == SharedSnapshotStore.activeDeviceId {
            var globalPrefs = VehiclePreferencesStore.load()
            globalPrefs.vehicleNickname = updated.displayName
            globalPrefs.fullChargeRangeKm = updated.fullChargeRangeKm
            globalPrefs.dailyCommuteRoundTripKm = updated.dailyCommuteRoundTripKm
            VehiclePreferencesStore.save(globalPrefs)
            LiFePO4CareStore.save(updated.careState)
        }
    }

    static func updateCareState(for deviceId: String, mutate: (inout LiFePO4CareState) -> Void) {
        var all = loadAll()
        if let idx = all.firstIndex(where: { $0.deviceId == deviceId }) {
            var care = all[idx].careState
            let before = care
            mutate(&care)
            guard care != before else { return }
            all[idx].careState = care
            saveAll(all, reloadWidget: false)
            if deviceId == SharedSnapshotStore.activeDeviceId || all.count == 1 {
                LiFePO4CareStore.save(care)
            }
        } else {
            var fallbackCare = LiFePO4CareStore.load()
            mutate(&fallbackCare)
            LiFePO4CareStore.save(fallbackCare)
        }
    }

    static func deleteProfile(deviceId: String) {
        var all = loadAll()
        all.removeAll { $0.deviceId == deviceId }
        SharedSnapshotStore.removeSnapshot(for: deviceId)
        saveAll(all, reloadWidget: true)
    }

    static func mergeImported(_ imported: [BatteryDeviceProfile]) {
        guard !imported.isEmpty else { return }
        var all = loadAll()
        let existingIDs = Set(all.map(\.deviceId))
        for p in imported where !existingIDs.contains(p.deviceId) {
            all.append(p)
        }
        saveAll(all, reloadWidget: true)
    }
}

// MARK: - 4. EWMA 智能续航预测模型与计算引擎（含除零与负值边界保护）
nonisolated enum RangeConfidenceLevel: String, Codable, Equatable, Sendable {
    case high = "高"
    case medium = "中"
    case low = "低"
}

nonisolated struct RangePredictionResult: Codable, Equatable, Sendable {
    let expectedKm: Int
    let conservativeKm: Int
    let ecoKm: Int
    let estimatedRideMinutes: Int
    let basisWhPerKm: Double
    let basisAhPerKm: Double
    let tempFactor: Double
    let isUsingLearnedModel: Bool
    let confidenceLevel: RangeConfidenceLevel
    let confidenceReason: String

    let commuteDistanceKm: Double
    let estimatedAfterCommuteSOC: Double?
    let isCommuteSufficient: Bool
    let commuteSummaryText: String
}

nonisolated enum RangePredictionEngine {
    static func predict(snapshot: BatterySnapshot,
                        prefs: VehiclePreferences = VehiclePreferencesStore.load(),
                        care: LiFePO4CareState? = nil,
                        referenceAvgSpeedKmh: Double = 22.0) -> RangePredictionResult {
        let profile = BatteryProfileStore.profile(for: snapshot.deviceId)
        let activePrefs = profile?.effectivePreferences(base: prefs) ?? prefs
        let activeCare = care ?? profile?.careState ?? LiFePO4CareStore.load()

        // 严格保证额定容量恒大于 1.0 Ah，消除 snapshot 与 profile 同时为 0 时的除零 Inf/NaN 风险
        let effectiveRatedAh = snapshot.validRatedAh ?? profile?.validRatedAh ?? 24.0
        let safeRemainingAh = max(0.0, snapshot.remainingAh.isNaN ? 0.0 : snapshot.remainingAh)
        let nominalV = snapshot.nominalPlatformVoltage
        let manualFullKm = max(activePrefs.fullChargeRangeKm, 15.0)
        let manualAhPerKm = effectiveRatedAh / manualFullKm

        var activeAhPerKm = manualAhPerKm
        var usingLearned = false
        if activePrefs.useAutoLearnedRange,
           let learnedAh = (activeCare.ewmaAhPerKm ?? activeCare.learnedAhPerKm),
           (0.10...0.95).contains(learnedAh),
           activeCare.learnedSampleKm >= 1.0 {
            let weight = min(1.0, max(0.30, activeCare.learnedSampleKm / 20.0))
            activeAhPerKm = manualAhPerKm * (1.0 - weight) + learnedAh * weight
            usingLearned = true
        }
        let activeWhPerKm = activeAhPerKm * nominalV

        var tempFactor = 1.0
        if activePrefs.winterTempCompensation, !snapshot.cellTempC.isNaN {
            let t = snapshot.cellTempC
            if t >= 20.0 {
                tempFactor = 1.0
            } else if t >= 0.0 {
                tempFactor = 0.80 + (t / 20.0) * 0.20
            } else {
                tempFactor = max(0.70, 0.80 + (t / 10.0) * 0.08)
            }
        }

        let uncalibratedDays = activeCare.daysSinceFullCharge()
        let confidence: RangeConfidenceLevel
        let reason: String

        if let days = uncalibratedDays, days > 22 {
            confidence = .low
            reason = "该电池已 \(days) 天未满充校准，库仑计可能存在漂移"
        } else if usingLearned && activeCare.learnedSampleKm >= 15.0 && (uncalibratedDays ?? 0) <= 22 {
            confidence = .high
            reason = String(format: "基于本电池 %.0f km 实测 (%.1f Wh/km) 校准", activeCare.learnedSampleKm, activeWhPerKm)
        } else if usingLearned {
            confidence = .medium
            reason = String(format: "已融合本电池 %.1f km 实测样本，继续骑行将更准", activeCare.learnedSampleKm)
        } else {
            confidence = .low
            reason = "按本电池预设满电 \(Int(manualFullKm))km 估算，带电骑行后自动学习"
        }

        let rawExpectedKm = max(0.0, (safeRemainingAh / max(activeAhPerKm, 0.05)) * tempFactor)
        let lowSpread: Double = (confidence == .high) ? 0.88 : (confidence == .medium ? 0.84 : 0.79)
        let highSpread: Double = (confidence == .high) ? 1.12 : (confidence == .medium ? 1.14 : 1.17)

        let expectedKm = Int(rawExpectedKm.rounded())
        let conservativeKm = max(0, Int((rawExpectedKm * lowSpread).rounded()))
        let ecoKm = max(expectedKm, Int((rawExpectedKm * highSpread).rounded()))

        let clampedSpeed = min(max(referenceAvgSpeedKmh > 5.0 ? referenceAvgSpeedKmh : 22.0, 14.0), 35.0)
        let rideMinutes = max(0, Int(((rawExpectedKm / clampedSpeed) * 60.0).rounded()))

        let commuteKm = max(0.0, activePrefs.dailyCommuteRoundTripKm)
        var afterCommuteSOC: Double? = nil
        var sufficient = true
        var commuteText = "未设置日常通勤距离"

        if commuteKm >= 1.0 {
            let neededAh = (commuteKm * activeAhPerKm) / max(tempFactor, 0.5)
            let neededSOC = (neededAh / effectiveRatedAh) * 100.0
            let currentSOC = snapshot.validSOCExact ?? min(100.0, (safeRemainingAh / effectiveRatedAh) * 100.0)
            let remainSOC = currentSOC - neededSOC
            afterCommuteSOC = max(-99.0, min(100.0, remainSOC))

            if remainSOC >= activePrefs.lowBatteryWarningPercent {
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

    static func ingestValidRideSample(for deviceId: String?,
                                      distanceKm: Double,
                                      consumedAh: Double,
                                      nominalVoltage: Double) {
        guard distanceKm >= 1.0, consumedAh >= 0.10 else { return }
        let sampleAhPerKm = consumedAh / distanceKm
        guard (0.12...0.85).contains(sampleAhPerKm) else { return }

        let alpha = 0.32
        let applyUpdate: (inout LiFePO4CareState) -> Void = { care in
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
        }

        if let deviceId = deviceId, !deviceId.isEmpty {
            BatteryProfileStore.updateCareState(for: deviceId, mutate: applyUpdate)
        } else {
            var care = LiFePO4CareStore.load()
            applyUpdate(&care)
            LiFePO4CareStore.save(care)
        }
    }
}

// MARK: - 5. 离线推算充电会话与灵动岛 (Live Activity) 属性契约
nonisolated struct ActiveChargingSession: Codable, Equatable, Sendable {
    var deviceId: String? = nil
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
        let rated = snap.effectiveRatedAh
        let safeRem = max(0.0, snap.remainingAh)
        let soc = snap.validSOCExact ?? min(100.0, (safeRem / rated) * 100.0)
        let deficitAh = max(0.0, rated - safeRem)

        let ccHours = deficitAh / max(snap.currentAmps, 0.35)
        let tailScale = soc >= 90.0 ? max(0.15, (100.0 - soc) / 10.0) : 1.0
        let tailSeconds = max(5.0, prefs.chargingTailMinutes) * 60.0 * tailScale
        let totalSeconds = max(120.0, ccHours * 3600.0 + tailSeconds)

        let now = Date()
        return ActiveChargingSession(
            deviceId: snap.deviceId,
            vehicleName: snap.displayTitle(prefs: prefs),
            ratedAh: rated,
            anchorSOC: soc,
            anchorRemainingAh: safeRem,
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
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
    case live
    case recent
    case warmCache
    case offlineCache
    case expiredCache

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
    var rawFaultHex: String? = nil

    let timestamp: Date

    /// 校验在 0~100% 物理合法区间内的 SOC，拒绝越界脏数据被展示为真实百分比
    var validSOCExact: Double? {
        guard let s = socExact, !s.isNaN, (0.0...100.0).contains(s) else { return nil }
        return s
    }

    /// 校验有效额定容量（>1Ah 且 <=1000Ah），过滤 0 或溢出值
    var validRatedAh: Double? {
        guard !ratedAh.isNaN, ratedAh > 1.0, ratedAh <= 1000.0 else { return nil }
        return ratedAh
    }

    /// 融合快照与档案的安全额定容量（恒 > 1.0 Ah）
    var effectiveRatedAh: Double {
        validRatedAh ?? BatteryProfileStore.profile(for: deviceId)?.validRatedAh ?? 24.0
    }

    var powerWatts: Double {
        guard totalVoltage > 0, !totalVoltage.isNaN, !currentAmps.isNaN else { return 0.0 }
        return abs(totalVoltage * currentAmps)
    }

    var effectiveCellCount: Int {
        if let c = cellCount, (4...24).contains(c) { return c }
        if let list = cellVoltages, (4...24).contains(list.count) { return list.count }
        return 15
    }

    var nominalPlatformVoltage: Double {
        Double(effectiveCellCount) * 3.2
    }

    var remainingEnergyWh: Double {
        max(0.0, remainingAh.isNaN ? 0.0 : remainingAh) * nominalPlatformVoltage
    }

    var ratedEnergyWh: Double {
        effectiveRatedAh * nominalPlatformVoltage
    }

    var currentCRate: Double {
        guard !currentAmps.isNaN else { return 0.0 }
        return abs(currentAmps) / effectiveRatedAh
    }

    var isSubZeroChargingHazard: Bool {
        currentAmps > 0.25 && cellTempC <= 1.0 && cellTempC >= -55.0
    }

    var isNearFullCharge: Bool {
        (validSOCExact ?? 0) >= 98.0 || (maxCellVoltage ?? 0) >= 3.55
    }

    /// 安全单体压差（mV）：拒绝 max < min 反转寄存器产生负压差，必要时由有效单串数组回填计算
    var cellDeltaMV: Int? {
        if let maxV = maxCellVoltage, let minV = minCellVoltage,
           (0.5...5.5).contains(maxV), (0.5...5.5).contains(minV), maxV >= minV {
            return Int(((maxV - minV) * 1000.0).rounded())
        }
        if let validCells = cellVoltages?.compactMap({ $0 }).filter({ (0.5...5.5).contains($0) }),
           validCells.count >= 2,
           let maxV = validCells.max(),
           let minV = validCells.min() {
            return Int(((maxV - minV) * 1000.0).rounded())
        }
        return nil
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
        if let profile = BatteryProfileStore.profile(for: deviceId) {
            return profile.displayName
        }
        let trimmed = prefs.vehicleNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deviceName : trimmed
    }

    func estimatedRangeKm(ahPerKm: Double = 0.32) -> Int {
        guard ahPerKm > 0 else { return 0 }
        return Int((max(0.0, remainingAh) / ahPerKm).rounded())
    }

    func smartEstimatedRangeKm(prefs: VehiclePreferences) -> Int {
        RangePredictionEngine.predict(snapshot: self, prefs: prefs).expectedKm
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

// MARK: - 8. 实车校准解码器（严格保留 F403 寄存器偏移，加固断路极值与越界过滤）
nonisolated enum YadiCalibratedDecoder {
    static func decode(bytes: [UInt8],
                       deviceId: String,
                       deviceName: String,
                       batterySN: String? = nil,
                       previousSnapshot: BatterySnapshot? = nil) -> BatterySnapshot? {
        guard bytes.count == 60 || bytes.count == 124 else { return nil }

        // 1. 总压 (offset 20, U16LE, 0.01V): 合法区间 0.01V ~ 200.00V，拒绝 0V 与 0xFFFF
        let rawTotalV = readU16LE(bytes, 20)
        guard (1...20000).contains(rawTotalV) else { return nil }
        let totalVoltage = Double(rawTotalV) / 100.0

        // 2. 电流 (offset 24, I16LE, 0.01A): 转换为 Int 再取绝对值避免 abs(Int16.min) 溢出，拦截 0x8000/0x7FFF (>300A) 故障极值
        let rawCurrent = Int(readI16LE(bytes, 24))
        guard abs(rawCurrent) <= 30000 else { return nil }
        let currentAmps = Double(rawCurrent) / 100.0

        // 3. 电芯与 MOS 温度 (offset 28 / 32, I16LE, 0.1°C): 拦截 NTC 断路/短路极值 (-3276.8°C / +3276.7°C)
        let rawCellTemp = Int(readI16LE(bytes, 28))
        let rawMosTemp  = Int(readI16LE(bytes, 32))
        guard (-550...1500).contains(rawCellTemp),
              (-550...1750).contains(rawMosTemp) else { return nil }
        let cellTempC = Double(rawCellTemp) / 10.0
        let mosTempC  = Double(rawMosTemp) / 10.0

        // 4. 极值单串电压 (offset 34 / 36, U16LE, 0.001V): 过滤非锂电物理范围及 max < min 寄存器反转
        let rawMaxCell = readU16LE(bytes, 34)
        let rawMinCell = readU16LE(bytes, 36)
        var maxCellV = (500...5500).contains(rawMaxCell) ? Double(rawMaxCell) / 1000.0 : nil
        var minCellV = (500...5500).contains(rawMinCell) ? Double(rawMinCell) / 1000.0 : nil
        if let maxV = maxCellV, let minV = minCellV, maxV < minV {
            maxCellV = nil
            minCellV = nil
        }

        // 5. SOC 与 SOH (offset 48 / 50, U16LE, 0.1%): 超出 100.0% 置 nil
        let rawSOC = readU16LE(bytes, 48)
        let socExact: Double? = rawSOC <= 1000 ? Double(rawSOC) / 10.0 : nil
        let socPercent = socExact.map { Int($0.rounded()) }

        let rawSOH = readU16LE(bytes, 50)
        let sohPercent: Double? = (1...1000).contains(rawSOH) ? Double(rawSOH) / 10.0 : nil

        // 6. 剩余容量与额定容量 (offset 52 / 56, U32LE, 0.001Ah): 拦截 0xFFFFFFFF 溢出与超额定 130% 乱码包
        let rawRemainingmAh = readU32LE(bytes, 52)
        let rawRatedmAh     = readU32LE(bytes, 56)
        guard rawRemainingmAh <= 1_000_000, rawRatedmAh <= 1_000_000 else { return nil }
        if rawRatedmAh >= 1000 && rawRemainingmAh > (rawRatedmAh * 13 / 10) {
            return nil
        }
        let remainingAh = Double(rawRemainingmAh) / 1000.0
        let ratedAh     = Double(rawRatedmAh) / 1000.0

        // 7. 硬件故障状态位 (offset 4..<12)：区分实车正常运行标志位与真实硬件保护故障
        let faultBytes = Array(bytes[4..<12])
        let anyRawBit = faultBytes.contains { $0 != 0 }
        let rawFaultHex: String? = anyRawBit ? faultBytes.map { String(format: "%02X", $0) }.joined() : nil

        var effectiveFaultBytes = faultBytes
        // 实车校准 1: byte[10] (index 6) bit 0x01 为放电运行/满把输出工况位 (0x0000000000000100)
        if (-15.0...60.0).contains(cellTempC), (minCellV ?? 3.0) >= 2.65, totalVoltage >= 40.0 {
            effectiveFaultBytes[6] &= ~UInt8(0x01)
        }
        // 实车校准 2: byte[6] (index 2) bit 0x10 为 100% 满充截止/均衡状态位 (0x0000100000000000)
        if ((socExact ?? 0.0) >= 98.0 || totalVoltage >= 49.8), (maxCellV ?? 3.60) < 3.72 {
            effectiveFaultBytes[2] &= ~UInt8(0x10)
        }
        let hasFault = effectiveFaultBytes.contains { $0 != 0 }

        // 8. 跨电池快照严格隔离 + 124B 整页电芯与循环次数解码
        let sameDevicePrev = (previousSnapshot?.deviceId == deviceId) ? previousSnapshot : nil
        var cycleCount = sameDevicePrev?.cycleCount
        var cellCount = sameDevicePrev?.cellCount
        var cellVoltages = sameDevicePrev?.cellVoltages

        if bytes.count == 124 {
            let count = Int(bytes[63])
            guard (1...24).contains(count), 68 + 2 * count <= bytes.count else { return nil }
            cellCount = count

            let rawCycles = readU16LE(bytes, 60)
            cycleCount = (rawCycles < 50000) ? Int(rawCycles) : nil

            var cells: [Double?] = []
            cells.reserveCapacity(count)
            for i in 0..<count {
                let rawMV = readU16LE(bytes, 68 + 2 * i)
                cells.append((500...5500).contains(rawMV) ? Double(rawMV) / 1000.0 : nil)
            }
            cellVoltages = cells

            let validCellValues = cells.compactMap { $0 }
            if (maxCellV == nil || minCellV == nil), validCellValues.count >= 2 {
                maxCellV = validCellValues.max()
                minCellV = validCellValues.min()
            }
        }

        return BatterySnapshot(
            deviceId: deviceId,
            deviceName: deviceName,
            batterySN: batterySN ?? sameDevicePrev?.batterySN,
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

// MARK: - 9. App Group 统一存储目录、多电池快照字典与零阻塞缓存管理
nonisolated enum SharedSnapshotStore {
    static let appGroupID = "group.com.bydtool.bydbattery"
    private static let latestFileName = "latest_snapshot.json"
    private static let byDeviceFileName = "snapshots_by_device.json"
    private static let activeDeviceKey = "active_battery_device_id"
    private static let lastReloadKey = "last_widget_reload_ts"

    private static let latestCache = DiskSyncedMemoryCache<BatterySnapshot>()
    private static let deviceMapCache = DiskSyncedMemoryCache<[String: BatterySnapshot]>()

    private static let resolvedContainer: (url: URL?, isAppGroup: Bool) = {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return (groupURL, true)
        }
        return (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first, false)
    }()

    static var isAppGroupActive: Bool {
        resolvedContainer.isAppGroup
    }

    static var sharedDefaults: UserDefaults {
        guard resolvedContainer.isAppGroup else { return .standard }
        return UserDefaults(suiteName: appGroupID) ?? .standard
    }

    static var activeDeviceId: String? {
        get {
            let stored = sharedDefaults.string(forKey: activeDeviceKey)
            if let s = stored, !s.isEmpty { return s }
            return loadLatestRaw()?.deviceId
        }
        set {
            if let newValue = newValue, !newValue.isEmpty {
                sharedDefaults.set(newValue, forKey: activeDeviceKey)
            } else {
                sharedDefaults.removeObject(forKey: activeDeviceKey)
            }
        }
    }

    static func containerDirectory() -> URL? {
        resolvedContainer.url
    }

    static func appDataDirectory() -> URL? {
        guard let base = containerDirectory()?.appendingPathComponent("AppData", isDirectory: true) else {
            return nil
        }
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }

    private static var latestFileURL: URL? {
        containerDirectory()?.appendingPathComponent(latestFileName)
    }

    private static var byDeviceFileURL: URL? {
        containerDirectory()?.appendingPathComponent(byDeviceFileName)
    }

    static func loadLatestRaw() -> BatterySnapshot? {
        latestCache.read(from: latestFileURL) { data in
            try? JSONDecoder().decode(BatterySnapshot.self, from: data)
        }
    }

    static func loadAllByDevice() -> [String: BatterySnapshot] {
        if let dict = deviceMapCache.read(from: byDeviceFileURL, decode: { data in
            try? JSONDecoder().decode([String: BatterySnapshot].self, from: data)
        }) {
            return dict
        }
        if let legacy = loadLatestRaw() {
            return [legacy.deviceId: legacy]
        }
        return [:]
    }

    static func save(_ snapshot: BatterySnapshot, makeActive: Bool = true, forceReloadWidget: Bool = false) {
        var dict = loadAllByDevice()
        let previous = dict[snapshot.deviceId] ?? latestCache.peekMemory()
        dict[snapshot.deviceId] = snapshot

        if let mapURL = byDeviceFileURL,
           let mapData = try? JSONEncoder().encode(dict) {
            try? mapData.write(to: mapURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            deviceMapCache.update(value: dict, at: mapURL)
        }

        BatteryProfileStore.ensureProfile(for: snapshot)

        if makeActive {
            activeDeviceId = snapshot.deviceId
            if let latestURL = latestFileURL,
               let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: latestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                latestCache.update(value: snapshot, at: latestURL)
            }
        }

        let lastReload = sharedDefaults.double(forKey: lastReloadKey)
        let now = Date().timeIntervalSince1970

        // 当 60B 快帧补齐为 124B 整页电芯与循环数据时，立即放行刷新小组件，避免首连大号小组件漏刷电芯柱谱
        let cellTelemetryArrived = (previous?.cellVoltages == nil && snapshot.cellVoltages != nil)
            || (previous?.cycleCount == nil && snapshot.cycleCount != nil)

        let stateChanged = (previous == nil)
            || (previous?.deviceId != snapshot.deviceId)
            || (previous?.socPercent != snapshot.socPercent)
            || (previous?.chargeStateText != snapshot.chargeStateText)
            || (previous?.hasHardwareFault != snapshot.hasHardwareFault)
            || cellTelemetryArrived

        if forceReloadWidget || stateChanged || (now - lastReload) >= 30 {
            sharedDefaults.set(now, forKey: lastReloadKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func load() -> BatterySnapshot? {
        let dict = loadAllByDevice()
        if let activeId = sharedDefaults.string(forKey: activeDeviceKey),
           let snap = dict[activeId] {
            return snap
        }
        return loadLatestRaw() ?? dict.values.max(by: { $0.timestamp < $1.timestamp })
    }

    static func load(for deviceId: String?) -> BatterySnapshot? {
        guard let id = deviceId, !id.isEmpty, id != "auto" else {
            return load()
        }
        let dict = loadAllByDevice()
        if let snap = dict[id] { return snap }
        if let raw = loadLatestRaw(), raw.deviceId == id { return raw }
        return nil
    }

    @discardableResult
    static func switchActiveDevice(to deviceId: String) -> BatterySnapshot? {
        activeDeviceId = deviceId
        let targetSnap = load(for: deviceId)
        if let snap = targetSnap,
           let latestURL = latestFileURL,
           let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: latestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            latestCache.update(value: snap, at: latestURL)
        }
        if let profile = BatteryProfileStore.profile(for: deviceId) {
            LiFePO4CareStore.save(profile.careState)
        }
        WidgetCenter.shared.reloadAllTimelines()
        return targetSnap
    }

    static func removeSnapshot(for deviceId: String) {
        var dict = loadAllByDevice()
        dict.removeValue(forKey: deviceId)
        if let mapURL = byDeviceFileURL,
           let mapData = try? JSONEncoder().encode(dict) {
            try? mapData.write(to: mapURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            deviceMapCache.update(value: dict, at: mapURL)
        } else {
            deviceMapCache.clear()
        }

        if activeDeviceId == deviceId {
            if let fallback = dict.values.max(by: { $0.timestamp < $1.timestamp }) {
                _ = switchActiveDevice(to: fallback.deviceId)
            } else {
                activeDeviceId = nil
                if let latestURL = latestFileURL {
                    try? FileManager.default.removeItem(at: latestURL)
                }
                latestCache.clear()
            }
        }
    }

    /// 修复已有共享文件的锁屏读取权限，补齐缺失的 latest_snapshot.json 并立即通知桌面/锁屏小组件刷新
    static func ensureUnlockedFileProtectionAndReloadWidget() {
        let fm = FileManager.default
        if let dir = containerDirectory(),
           let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for fileURL in files where fileURL.pathExtension == "json" {
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: fileURL.path
                )
            }
        }

        if let latestURL = latestFileURL, !fm.fileExists(atPath: latestURL.path) {
            let dict = loadAllByDevice()
            let candidate = activeDeviceId.flatMap { dict[$0] }
                ?? dict.values.max(by: { $0.timestamp < $1.timestamp })
            if let snap = candidate, let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: latestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                latestCache.update(value: snap, at: latestURL)
            }
        }

        sharedDefaults.set(Date().timeIntervalSince1970, forKey: lastReloadKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func mergeImportedSnapshots(_ imported: [String: BatterySnapshot]?) {
        guard let imported = imported, !imported.isEmpty else { return }
        var dict = loadAllByDevice()
        for (k, v) in imported {
            if let existing = dict[k] {
                if v.timestamp > existing.timestamp { dict[k] = v }
            } else {
                dict[k] = v
            }
        }
        if let mapURL = byDeviceFileURL,
           let mapData = try? JSONEncoder().encode(dict) {
            try? mapData.write(to: mapURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            deviceMapCache.update(value: dict, at: mapURL)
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
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cache.update(value: summary, at: url)

        let defaults = SharedSnapshotStore.sharedDefaults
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


// MARK: - 10. 桌面小组件后台静默蓝牙刷新桥接与 90s 状态回执
nonisolated struct WidgetSilentRefreshOutcome: Codable, Equatable, Sendable {
    nonisolated enum Status: String, Codable, Equatable, Sendable {
        case synced = "synced"
        case unreachable = "unreachable"
    }

    let status: Status
    let message: String
    let targetDeviceId: String?
    let timestamp: Date
}

nonisolated enum WidgetSyncFeedbackStore {
    static let ttlSeconds: TimeInterval = 90.0
    private static let fileName = "widget_sync_feedback.json"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ outcome: WidgetSilentRefreshOutcome) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(outcome) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func loadValid(for deviceId: String?, now: Date = Date()) -> WidgetSilentRefreshOutcome? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let outcome = try? JSONDecoder().decode(WidgetSilentRefreshOutcome.self, from: data) else {
            return nil
        }
        let age = now.timeIntervalSince(outcome.timestamp)
        guard age >= -5.0 && age < ttlSeconds else {
            return nil
        }
        if let target = outcome.targetDeviceId, !target.isEmpty, target != "auto",
           let req = deviceId, !req.isEmpty, req != "auto",
           target != req {
            return nil
        }
        return outcome
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

@MainActor
final class BackgroundBLERefreshBridge {
    static let shared = BackgroundBLERefreshBridge()
    var refreshHandler: ((String?) async -> WidgetSilentRefreshOutcome)?

    func runRefresh(for targetDeviceId: String?) async -> WidgetSilentRefreshOutcome? {
        guard let handler = refreshHandler else { return nil }
        return await handler(targetDeviceId)
    }
}

struct RefreshBatteryIntent: LiveActivityIntent {
    nonisolated static var title: LocalizedStringResource { "蓝牙静默刷新电池数据" }
    nonisolated static var openAppWhenRun: Bool { false }
    nonisolated static var isDiscoverable: Bool { false }

    @Parameter(title: "目标电池标识", default: "auto")
    var targetDeviceId: String

    nonisolated init() {}

    init(targetDeviceId: String) {
        self.targetDeviceId = targetDeviceId
    }

    func perform() async throws -> some IntentResult {
        let requestedId = self.targetDeviceId
        if let outcome = await BackgroundBLERefreshBridge.shared.runRefresh(for: requestedId) {
            WidgetSyncFeedbackStore.save(outcome)
        }
        SharedSnapshotStore.ensureUnlockedFileProtectionAndReloadWidget()
        return .result()
    }
}
