import Foundation
import Combine

// MARK: - 1. 五要素电池异常诊断与“黑匣子”历史档案模型
nonisolated enum AnomalySeverity: String, Codable, Equatable, Sendable {
    case critical = "critical"
    case warning  = "warning"
    case notice   = "notice"

    var label: String {
        switch self {
        case .critical: return "严重警告"
        case .warning:  return "异常注意"
        case .notice:   return "养护提示"
        }
    }

    var rank: Int {
        switch self {
        case .critical: return 3
        case .warning:  return 2
        case .notice:   return 1
        }
    }
}

nonisolated enum AnomalyCategory: String, Codable, Equatable, Sendable {
    case bmsHardwareFault   = "bms_hardware_fault"
    case subZeroCharging    = "subzero_charging"
    case highTemperature    = "high_temperature"
    case cellUndervoltage   = "cell_undervoltage"
    case cellOvervoltage    = "cell_overvoltage"
    case cellImbalance      = "cell_imbalance"
    case heavyVoltageSag    = "heavy_voltage_sag"
}

nonisolated struct AnomalyEvent: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let deviceId: String
    let deviceName: String
    let timestamp: Date
    let category: AnomalyCategory
    let severity: AnomalySeverity

    var whatHappened: String
    var triggerParameter: String
    var severityDescription: String
    var possibleCauses: [String]
    var recommendedAction: String

    let rawFaultHex: String?
    var snapshotSummary: String
    var isAcknowledged: Bool = false
}

// MARK: - 2. 在线 + 离线双模充电历史账本模型
nonisolated struct ChargingRecord: Codable, Identifiable, Equatable, Sendable {
    nonisolated enum Source: String, Codable, Equatable, Sendable {
        case liveBLE = "live_ble"
        case offlineInferred = "offline_inferred"

        var label: String {
            switch self {
            case .liveBLE: return "蓝牙在线记录"
            case .offlineInferred: return "离线补能识别"
            }
        }
    }

    let id: UUID
    let deviceId: String
    let deviceName: String
    let source: Source
    let startTime: Date
    let endTime: Date
    let startSOC: Double
    let endSOC: Double
    let startVoltage: Double
    let endVoltage: Double
    let chargedAh: Double
    let estimatedChargedWh: Double
    let peakChargingWatts: Double?
    let avgChargingAmps: Double?
    let maxCellTempC: Double?
    let isFullBalanced: Bool
}

// MARK: - 3. 长期电池健康与双轨容量/压差每日采样模型
nonisolated struct BatteryHealthSample: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let deviceId: String
    let dayKey: String
    var timestamp: Date
    var bmsReportedSOH: Double?
    var bmsCycleCount: Int?
    var ratedAh: Double
    var estimatedFullCapacityAh: Double?
    var restingCellDeltaMV: Int?
    var maxLoadCellDeltaMV: Int?
    var minLoadVoltage: Double?
    var cellTempC: Double
}

// MARK: - 4. 调试与回归测试场景夹具（含多电池切换隔离测试场景）
nonisolated enum DebugSampleScenario: String, CaseIterable, Identifiable, Sendable {
    case healthyCommute = "常规健康静置 (主电池 FD9Y0449 · 76.5%)"
    case secondBatteryPack = "切换第 2 块备用电池 (FD8820 · 20Ah · 91.0%)"
    case winterLowBattery = "当前电池：冬季低温低电 (17.2% · 2.5°C)"
    case cellWeakAndFault = "当前电池：单串掉队欠压 + BMS 故障码"
    case subZeroCharging  = "当前电池：零下低温充电告警 (-1.5°C)"
    case overnightFullChargeJump = "当前电池：模拟隔夜离线充满跳变 (-> 99.5%)"

    var id: String { rawValue }
}

// MARK: - 5. 电池智能诊断、分设备充电账本与健康档案中心
@MainActor
final class BatteryIntelligenceCenter: ObservableObject {
    static let shared = BatteryIntelligenceCenter()

    @Published var activeAnomalies: [AnomalyEvent] = []
    @Published var anomalyHistory: [AnomalyEvent] = []
    @Published var chargingLedger: [ChargingRecord] = []
    @Published var healthSamples: [BatteryHealthSample] = []
    @Published var recentOfflineChargeNotice: ChargingRecord? = nil

    private struct LiveChargeTracker {
        let startSnap: BatterySnapshot
        var latestSnap: BatterySnapshot
        var peakWatts: Double
        var ampSum: Double
        var sampleCount: Int
        var maxTempC: Double
        var quietTickCount: Int
    }

    private var liveTrackersByDevice: [String: LiveChargeTracker] = [:]
    private var anchorsByDevice: [String: BatterySnapshot] = [:]
    private var lastChargeDetectedByDevice: [String: Date] = [:]
    private var lastAnomalyArchiveTimeByCategory: [String: Date] = [:]
    private var dismissedActiveKeys: Set<String> = []

    var lastChargeDetectedAt: Date {
        if let activeId = SharedSnapshotStore.activeDeviceId,
           let ts = lastChargeDetectedByDevice[activeId] {
            return ts
        }
        return lastChargeDetectedByDevice.values.max() ?? .distantPast
    }

    func lastChargeDetected(for deviceId: String?) -> Date {
        guard let id = deviceId, !id.isEmpty else { return lastChargeDetectedAt }
        return lastChargeDetectedByDevice[id] ?? .distantPast
    }

    private let anomaliesFileName = "anomaly_events.json"
    private let ledgerFileName    = "charging_ledger.json"
    private let healthFileName    = "health_samples.json"
    private let anchorsMapFileName = "ledger_anchors_by_device.json"
    private let legacyAnchorFileName = "last_ledger_anchor.json"

    init() {
        loadAllArchives()
        if let cached = SharedSnapshotStore.load() {
            activeAnomalies = filterDismissedAlerts(Self.evaluateAnomalies(for: cached), for: cached.deviceId)
        }
    }

    private func filterDismissedAlerts(_ alerts: [AnomalyEvent], for deviceId: String) -> [AnomalyEvent] {
        let currentKeys = Set(alerts.map { "\($0.deviceId)_\($0.category.rawValue)" })
        dismissedActiveKeys = dismissedActiveKeys.filter { key in
            !key.hasPrefix("\(deviceId)_") || currentKeys.contains(key)
        }
        return alerts.filter { !dismissedActiveKeys.contains("\($0.deviceId)_\($0.category.rawValue)") }
    }

    // MARK: - 多电池筛选查询接口
    func chargingRecords(for deviceId: String?) -> [ChargingRecord] {
        guard let id = deviceId, !id.isEmpty else { return chargingLedger }
        return chargingLedger.filter { $0.deviceId == id }
    }

    func anomalyEvents(for deviceId: String?) -> [AnomalyEvent] {
        guard let id = deviceId, !id.isEmpty else { return anomalyHistory }
        return anomalyHistory.filter { $0.deviceId == id }
    }

    func healthSamples(for deviceId: String?) -> [BatteryHealthSample] {
        guard let id = deviceId, !id.isEmpty else { return healthSamples }
        return healthSamples.filter { $0.deviceId == id }
    }


    static func isBenignOperationalStatusHex(_ hex: String?, snapshotSummary: String = "") -> Bool {
        guard let h = hex?.uppercased() else { return false }
        if h == "0000000000000100" { return true }
        if h == "0000100000000000" && (snapshotSummary.contains("100.0%") || snapshotSummary.contains("99.")) {
            return true
        }
        return false
    }

    private func purgeBenignStatusFalsePositivesIfNeeded() {
        let before = anomalyHistory.count
        anomalyHistory.removeAll { ev in
            ev.category == .bmsHardwareFault && Self.isBenignOperationalStatusHex(ev.rawFaultHex, snapshotSummary: ev.snapshotSummary)
        }
        activeAnomalies.removeAll { ev in
            ev.category == .bmsHardwareFault && Self.isBenignOperationalStatusHex(ev.rawFaultHex, snapshotSummary: ev.snapshotSummary)
        }
        if anomalyHistory.count != before {
            saveAnomalyHistory()
        }
    }

    func refreshActiveAnomalies(for snapshot: BatterySnapshot?) {
        if let snap = snapshot {
            activeAnomalies = filterDismissedAlerts(Self.evaluateAnomalies(for: snap), for: snap.deviceId)
        } else {
            activeAnomalies = []
        }
    }

    /// 供沙盒模拟“隔夜离线充满跳变”时将现有锚点回拨 6 小时，贴合真实隔夜离线充电物理时间窗
    func backdateAnchorForOvernightSimulation(deviceId: String, hoursAgo: Double = 6.0) {
        let simulatedPast = Date().addingTimeInterval(-max(1.0, hoursAgo) * 3600.0)
        liveTrackersByDevice.removeValue(forKey: deviceId)
        guard let existing = anchorsByDevice[deviceId] else { return }
        let backdated = BatterySnapshot(
            deviceId: existing.deviceId,
            deviceName: existing.deviceName,
            batterySN: existing.batterySN,
            socExact: existing.socExact,
            socPercent: existing.socPercent,
            sohPercent: existing.sohPercent,
            totalVoltage: existing.totalVoltage,
            currentAmps: 0.0,
            remainingAh: existing.remainingAh,
            ratedAh: existing.ratedAh,
            cellTempC: existing.cellTempC,
            mosTempC: existing.mosTempC,
            maxCellVoltage: existing.maxCellVoltage,
            minCellVoltage: existing.minCellVoltage,
            hasHardwareFault: existing.hasHardwareFault,
            cycleCount: existing.cycleCount,
            cellCount: existing.cellCount,
            cellVoltages: existing.cellVoltages,
            rawFaultHex: existing.rawFaultHex,
            timestamp: simulatedPast
        )
        saveAnchor(backdated)
    }

    // MARK: - 核心入口：处理每次收到的 BMS 快照
    func processIncomingSnapshot(_ snap: BatterySnapshot, isFullPage: Bool, resetDismissedForTest: Bool = false) {
        if resetDismissedForTest {
            dismissedActiveKeys = dismissedActiveKeys.filter { !$0.hasPrefix("\(snap.deviceId)_") }
        }
        let rawAlerts = Self.evaluateAnomalies(for: snap)
        activeAnomalies = filterDismissedAlerts(rawAlerts, for: snap.deviceId)
        archiveNewAnomaliesIfNeeded(rawAlerts)

        var deepEstimatedCapacityAh: Double? = nil
        if let cap = processChargingAndJumpDetection(snap) {
            deepEstimatedCapacityAh = cap
        }

        if isFullPage || deepEstimatedCapacityAh != nil {
            updateDailyHealthSample(
                with: snap,
                newlyEstimatedCapacityAh: deepEstimatedCapacityAh,
                includeCellDelta: isFullPage
            )
        }
    }

    func acknowledgeAnomaly(_ id: UUID) {
        var matchedKey: String? = nil

        if let idx = anomalyHistory.firstIndex(where: { $0.id == id }) {
            anomalyHistory[idx].isAcknowledged = true
            let ev = anomalyHistory[idx]
            matchedKey = "\(ev.deviceId)_\(ev.category.rawValue)"
            saveAnomalyHistory()
        }

        if let activeIdx = activeAnomalies.firstIndex(where: { $0.id == id }) {
            let ev = activeAnomalies[activeIdx]
            matchedKey = "\(ev.deviceId)_\(ev.category.rawValue)"
        }

        if let key = matchedKey {
            dismissedActiveKeys.insert(key)
            activeAnomalies.removeAll { "\($0.deviceId)_\($0.category.rawValue)" == key }

            var historyChanged = false
            for i in anomalyHistory.indices {
                let itemKey = "\(anomalyHistory[i].deviceId)_\(anomalyHistory[i].category.rawValue)"
                if itemKey == key && !anomalyHistory[i].isAcknowledged {
                    anomalyHistory[i].isAcknowledged = true
                    historyChanged = true
                }
            }
            if historyChanged {
                saveAnomalyHistory()
            }
        }
    }

    func clearRecentOfflineChargeNotice() {
        recentOfflineChargeNotice = nil
    }

    func deleteChargingRecord(_ record: ChargingRecord) {
        chargingLedger.removeAll { $0.id == record.id }
        saveChargingLedger()
    }

    func clearAcknowledgedAnomalies(for deviceId: String? = nil) {
        anomalyHistory.removeAll { item in
            item.isAcknowledged && (deviceId == nil || item.deviceId == deviceId)
        }
        if let devId = deviceId {
            let remainingCategories = Set(anomalyHistory.filter { $0.deviceId == devId && !$0.isAcknowledged }.map(\.category))
            activeAnomalies.removeAll { $0.deviceId == devId && !remainingCategories.contains($0.category) }
        } else if anomalyHistory.isEmpty {
            for item in activeAnomalies {
                dismissedActiveKeys.insert("\(item.deviceId)_\(item.category.rawValue)")
            }
            activeAnomalies.removeAll()
        }
        saveAnomalyHistory()
    }

    func resetAllAnomaliesAndSandboxPollution() {
        dismissedActiveKeys.removeAll()
        activeAnomalies = []
        anomalyHistory = []
        recentOfflineChargeNotice = nil
        lastAnomalyArchiveTimeByCategory.removeAll()
        liveTrackersByDevice.removeAll()
        saveAnomalyHistory()

        var healthModified = false
        for i in healthSamples.indices {
            if healthSamples[i].deviceId.hasPrefix("SIMULATOR-") || healthSamples[i].maxLoadCellDeltaMV == 383 {
                healthSamples[i].maxLoadCellDeltaMV = nil
                healthSamples[i].minLoadVoltage = nil
                healthSamples[i].restingCellDeltaMV = 2
                healthModified = true
            }
        }
        if healthModified {
            saveHealthSamples()
        }

        let allProfiles = BatteryProfileStore.loadAll()
        for p in allProfiles where (p.deviceId.hasPrefix("SIMULATOR-") || p.careState.maxRecordedLoadDeltaMV == 383) {
            BatteryProfileStore.updateCareState(for: p.deviceId) { care in
                care.maxRecordedLoadDeltaMV = nil
            }
        }
    }

    func latestEstimatedFullCapacityAh(for deviceId: String? = nil) -> (capacityAh: Double, sampleCount: Int)? {
        let filtered = healthSamples.filter { sample in
            sample.estimatedFullCapacityAh != nil && (deviceId == nil || sample.deviceId == deviceId)
        }
        let recentCaps = filtered.prefix(3).compactMap(\.estimatedFullCapacityAh)
        guard !recentCaps.isEmpty else { return nil }
        let avg = recentCaps.reduce(0.0, +) / Double(recentCaps.count)
        return (avg, filtered.count)
    }

    // MARK: - 按 deviceId 严格隔离的在线充电跟踪与离线容量跳变检测（消除双倍记账与瞬时库仑跳变误判）
    private func processChargingAndJumpDetection(_ snap: BatterySnapshot) -> Double? {
        let devId = snap.deviceId
        var estimatedCapFromCharge: Double? = nil

        // 分支 A：正向充电电流 (> +0.30A)
        if snap.currentAmps > 0.30 {
            lastChargeDetectedByDevice[devId] = snap.timestamp
            if var tracker = liveTrackersByDevice[devId] {
                tracker.latestSnap = snap
                tracker.peakWatts = max(tracker.peakWatts, snap.powerWatts)
                tracker.ampSum += snap.currentAmps
                tracker.sampleCount += 1
                tracker.maxTempC = max(tracker.maxTempC, snap.cellTempC)
                tracker.quietTickCount = 0
                liveTrackersByDevice[devId] = tracker
            } else {
                let baseStart: BatterySnapshot
                if let anchor = anchorsByDevice[devId],
                   snap.remainingAh >= anchor.remainingAh,
                   snap.timestamp.timeIntervalSince(anchor.timestamp) < 86400 * 3 {
                    baseStart = anchor
                } else {
                    baseStart = snap
                }
                liveTrackersByDevice[devId] = LiveChargeTracker(
                    startSnap: baseStart,
                    latestSnap: snap,
                    peakWatts: snap.powerWatts,
                    ampSum: snap.currentAmps,
                    sampleCount: 1,
                    maxTempC: snap.cellTempC,
                    quietTickCount: 0
                )
            }

            if (snap.validSOCExact ?? 0) < 88.0 && snap.currentAmps >= 1.0 {
                BatteryProfileStore.updateCareState(for: devId) { care in
                    if let prevA = care.typicalChargerAmps {
                        care.typicalChargerAmps = prevA * 0.8 + snap.currentAmps * 0.2
                    } else {
                        care.typicalChargerAmps = snap.currentAmps
                    }
                }
            }
            return nil
        }

        // 分支 B：存在挂起的在线充电会话且当前电流已归零（互斥结算，严禁穿透进分支 C 产生二次记账）
        if var tracker = liveTrackersByDevice[devId] {
            let gapSinceLive = snap.timestamp.timeIntervalSince(tracker.latestSnap.timestamp)

            // 场景 B1：插电连蓝牙后人离开断联（间隔 > 5 分钟），重连时已充满或停充 —— 首帧直接单笔闭环结算
            if gapSinceLive > 300 {
                let endSnap = snap.remainingAh >= tracker.latestSnap.remainingAh ? snap : tracker.latestSnap
                let totalDeltaAh = endSnap.remainingAh - tracker.startSnap.remainingAh
                let offlineGainAh = snap.remainingAh - tracker.latestSnap.remainingAh

                if totalDeltaAh >= 0.40 {
                    let mostlyOffline = offlineGainAh >= 1.0
                    let avgAmps = (!mostlyOffline && tracker.sampleCount > 0) ? (tracker.ampSum / Double(tracker.sampleCount)) : nil
                    let record = buildChargingRecord(
                        source: mostlyOffline ? .offlineInferred : .liveBLE,
                        startSnap: tracker.startSnap,
                        endSnap: endSnap,
                        chargedAh: totalDeltaAh,
                        peakWatts: mostlyOffline ? nil : tracker.peakWatts,
                        avgAmps: avgAmps,
                        maxTempC: mostlyOffline ? nil : tracker.maxTempC
                    )
                    chargingLedger.insert(record, at: 0)
                    saveChargingLedger()
                    lastChargeDetectedByDevice[devId] = snap.timestamp
                    if mostlyOffline {
                        recentOfflineChargeNotice = record
                    }
                    if record.isFullBalanced {
                        BatteryProfileStore.updateCareState(for: devId) { care in
                            care.lastFullChargeDate = snap.timestamp
                        }
                    }
                    estimatedCapFromCharge = Self.estimateCapacityFromCharge(startSnap: tracker.startSnap, endSnap: endSnap, chargedAh: totalDeltaAh)
                }
                liveTrackersByDevice.removeValue(forKey: devId)
                saveAnchor(snap)
                return estimatedCapFromCharge
            }

            // 场景 B2：蓝牙保持在线状态拔枪，等待连续 2 帧零电流防抖确认（第 1 帧直接返回，不穿透分支 C）
            tracker.quietTickCount += 1
            if tracker.quietTickCount < 2 {
                liveTrackersByDevice[devId] = tracker
                return nil
            }

            let endSnap = snap.remainingAh >= tracker.latestSnap.remainingAh ? snap : tracker.latestSnap
            let deltaAh = endSnap.remainingAh - tracker.startSnap.remainingAh
            if deltaAh >= 0.40 {
                let avgAmps = tracker.sampleCount > 0 ? (tracker.ampSum / Double(tracker.sampleCount)) : nil
                let record = buildChargingRecord(
                    source: .liveBLE,
                    startSnap: tracker.startSnap,
                    endSnap: endSnap,
                    chargedAh: deltaAh,
                    peakWatts: tracker.peakWatts,
                    avgAmps: avgAmps,
                    maxTempC: tracker.maxTempC
                )
                chargingLedger.insert(record, at: 0)
                saveChargingLedger()
                if record.isFullBalanced {
                    BatteryProfileStore.updateCareState(for: devId) { care in
                        care.lastFullChargeDate = snap.timestamp
                    }
                }
                estimatedCapFromCharge = Self.estimateCapacityFromCharge(startSnap: tracker.startSnap, endSnap: endSnap, chargedAh: deltaAh)
            }
            liveTrackersByDevice.removeValue(forKey: devId)
            saveAnchor(snap)
            return estimatedCapFromCharge
        }

        // 分支 C：纯离线补能跳变检测（校验离线时长 >= 60s 且隐含平均充电电流符合 <= max(2C, 40A) 物理上限）
        if let anchor = anchorsByDevice[devId] {
            let deltaAh = snap.remainingAh - anchor.remainingAh
            let elapsedSec = snap.timestamp.timeIntervalSince(anchor.timestamp)
            if deltaAh >= 1.50, elapsedSec >= 60.0 {
                let impliedAmps = deltaAh / (elapsedSec / 3600.0)
                let maxPlausibleAmps = max(snap.effectiveRatedAh * 2.0, 40.0)

                if impliedAmps <= maxPlausibleAmps {
                    lastChargeDetectedByDevice[devId] = snap.timestamp
                    let record = buildChargingRecord(
                        source: .offlineInferred,
                        startSnap: anchor,
                        endSnap: snap,
                        chargedAh: deltaAh,
                        peakWatts: nil,
                        avgAmps: nil,
                        maxTempC: nil
                    )
                    chargingLedger.insert(record, at: 0)
                    saveChargingLedger()
                    recentOfflineChargeNotice = record

                    if record.isFullBalanced {
                        BatteryProfileStore.updateCareState(for: devId) { care in
                            care.lastFullChargeDate = snap.timestamp
                        }
                    }
                    estimatedCapFromCharge = Self.estimateCapacityFromCharge(startSnap: anchor, endSnap: snap, chargedAh: deltaAh)
                }
            }
        }

        saveAnchor(snap)
        return estimatedCapFromCharge
    }

    private func buildChargingRecord(source: ChargingRecord.Source,
                                     startSnap: BatterySnapshot,
                                     endSnap: BatterySnapshot,
                                     chargedAh: Double,
                                     peakWatts: Double?,
                                     avgAmps: Double?,
                                     maxTempC: Double?) -> ChargingRecord {
        let rated = endSnap.effectiveRatedAh
        let s0 = startSnap.validSOCExact ?? min(100.0, (max(0.0, startSnap.remainingAh) / rated) * 100.0)
        let s1 = endSnap.validSOCExact ?? min(100.0, (max(0.0, endSnap.remainingAh) / rated) * 100.0)
        let chargePlatformV = Double(endSnap.effectiveCellCount) * 3.38
        let estWh = chargedAh * chargePlatformV
        let fullBalanced = endSnap.isNearFullCharge || s1 >= 97.5

        return ChargingRecord(
            id: UUID(),
            deviceId: endSnap.deviceId,
            deviceName: endSnap.deviceName,
            source: source,
            startTime: startSnap.timestamp,
            endTime: endSnap.timestamp,
            startSOC: s0,
            endSOC: s1,
            startVoltage: startSnap.totalVoltage,
            endVoltage: endSnap.totalVoltage,
            chargedAh: chargedAh,
            estimatedChargedWh: estWh,
            peakChargingWatts: peakWatts,
            avgChargingAmps: avgAmps,
            maxCellTempC: maxTempC,
            isFullBalanced: fullBalanced
        )
    }

    private static func estimateCapacityFromCharge(startSnap: BatterySnapshot, endSnap: BatterySnapshot, chargedAh: Double) -> Double? {
        guard let s0 = startSnap.validSOCExact, let s1 = endSnap.validSOCExact else { return nil }
        let deltaSOC = s1 - s0
        guard deltaSOC >= 50.0, chargedAh >= 5.0 else { return nil }
        let inferredFullAh = chargedAh / (deltaSOC / 100.0)
        let rated = endSnap.effectiveRatedAh
        guard inferredFullAh >= rated * 0.45 && inferredFullAh <= rated * 1.12 else { return nil }
        return inferredFullAh
    }

    // MARK: - 每日健康快照归档
    private func updateDailyHealthSample(with snap: BatterySnapshot,
                                         newlyEstimatedCapacityAh: Double?,
                                         includeCellDelta: Bool = true) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let todayKey = df.string(from: snap.timestamp)

        let isResting = includeCellDelta && abs(snap.currentAmps) <= 0.35
        let isUnderLoad = includeCellDelta && snap.currentAmps < -2.0
        let delta = includeCellDelta ? snap.cellDeltaMV : nil

        if let idx = healthSamples.firstIndex(where: { $0.deviceId == snap.deviceId && $0.dayKey == todayKey }) {
            var item = healthSamples[idx]
            item.timestamp = snap.timestamp
            if let soh = snap.sohPercent { item.bmsReportedSOH = soh }
            if let cyc = snap.cycleCount { item.bmsCycleCount = cyc }
            if let estCap = newlyEstimatedCapacityAh { item.estimatedFullCapacityAh = estCap }
            if isResting, let d = delta, d >= 0 {
                item.restingCellDeltaMV = min(item.restingCellDeltaMV ?? d, d)
            }
            if isUnderLoad, let d = delta, d >= 0 {
                item.maxLoadCellDeltaMV = max(item.maxLoadCellDeltaMV ?? d, d)
                item.minLoadVoltage = min(item.minLoadVoltage ?? snap.totalVoltage, snap.totalVoltage)
            }
            item.cellTempC = snap.cellTempC
            healthSamples[idx] = item
        } else {
            let sample = BatteryHealthSample(
                id: UUID(),
                deviceId: snap.deviceId,
                dayKey: todayKey,
                timestamp: snap.timestamp,
                bmsReportedSOH: snap.sohPercent,
                bmsCycleCount: snap.cycleCount,
                ratedAh: snap.effectiveRatedAh,
                estimatedFullCapacityAh: newlyEstimatedCapacityAh,
                restingCellDeltaMV: isResting ? delta : nil,
                maxLoadCellDeltaMV: isUnderLoad ? delta : nil,
                minLoadVoltage: isUnderLoad ? snap.totalVoltage : nil,
                cellTempC: snap.cellTempC
            )
            healthSamples.insert(sample, at: 0)
            if healthSamples.count > 500 {
                healthSamples = Array(healthSamples.prefix(500))
            }
        }
        saveHealthSamples()
    }

    // MARK: - 五要素结构化异常诊断规则引擎
    static func evaluateAnomalies(for snap: BatterySnapshot) -> [AnomalyEvent] {
        var results: [AnomalyEvent] = []
        let socDisplay = snap.validSOCExact.map { String(format: "%.1f%%", $0) } ?? "未知SOC"
        let deltaDisplay = snap.cellDeltaMV.map { "\($0) mV" } ?? "--"
        let summary = String(
            format: "SOC %@ · 总压 %.2fV · 电流 %+.2fA · 电芯 %.1f°C · 压差 %@",
            socDisplay,
            snap.totalVoltage,
            snap.currentAmps,
            snap.cellTempC,
            deltaDisplay
        )

        let cellExtremes: (minIdx: Int?, maxIdx: Int?) = {
            guard let list = snap.cellVoltages else { return (nil, nil) }
            var minI: Int? = nil, maxI: Int? = nil
            var minV = Double.greatestFiniteMagnitude, maxV = -Double.greatestFiniteMagnitude
            for (idx, valOpt) in list.enumerated() {
                guard let v = valOpt else { continue }
                if v < minV { minV = v; minI = idx + 1 }
                if v > maxV { maxV = v; maxI = idx + 1 }
            }
            return (minI, maxI)
        }()

        if snap.hasHardwareFault {
            let hexText = snap.rawFaultHex ?? "非零状态位"
            results.append(AnomalyEvent(
                id: UUID(),
                deviceId: snap.deviceId,
                deviceName: snap.deviceName,
                timestamp: snap.timestamp,
                category: .bmsHardwareFault,
                severity: .critical,
                whatHappened: "电池保护板（BMS）触发硬件级保护或告警标志",
                triggerParameter: "故障寄存器原始值: 0x\(hexText)",
                severityDescription: "高优先级硬件级告警，保护板可能已限制或准备切断充放电回路",
                possibleCauses: [
                    "单串电芯电压触及保护板设定的过压或欠压门限",
                    "瞬时放电电流过大、外部线路短路或充电器输出异常",
                    "电池包内部温度探头检测到超出安全工作窗口"
                ],
                recommendedAction: "请暂停骑行或拔除充电器，结合下方单体电压与温度排查；静置 15 分钟后重连观察告警是否解除。切勿自行拆解电池外壳，若持续报警请凭此故障码联系售后网点检测。",
                rawFaultHex: snap.rawFaultHex,
                snapshotSummary: summary
            ))
        }

        if snap.isSubZeroChargingHazard {
            results.append(AnomalyEvent(
                id: UUID(),
                deviceId: snap.deviceId,
                deviceName: snap.deviceName,
                timestamp: snap.timestamp,
                category: .subZeroCharging,
                severity: .critical,
                whatHappened: "检测到冰点低温环境下正在对磷酸铁锂电池充电",
                triggerParameter: String(format: "电芯温度 %.1f°C · 充电电流 +%.2fA", snap.cellTempC, snap.currentAmps),
                severityDescription: "严重影响电芯寿命与安全，0°C 以下充电易诱发不可逆负极析锂",
                possibleCauses: [
                    "冬季严寒室外或露天车棚直接插电充电",
                    "车辆刚结束低温停放，电芯内部温度低于 0°C"
                ],
                recommendedAction: "请立即拔除充电器停止充电！如条件允许，请将电池移至 5°C 以上的室内温暖环境静置回温后再充电。",
                rawFaultHex: snap.rawFaultHex,
                snapshotSummary: summary
            ))
        }

        let isChargingHighTemp = snap.currentAmps > 0.25 && snap.cellTempC >= 43.0
        if snap.cellTempC >= 45.0 || snap.mosTempC >= 65.0 || isChargingHighTemp {
            let isCritical = snap.cellTempC >= 55.0 || snap.mosTempC >= 80.0
            results.append(AnomalyEvent(
                id: UUID(),
                deviceId: snap.deviceId,
                deviceName: snap.deviceName,
                timestamp: snap.timestamp,
                category: .highTemperature,
                severity: isCritical ? .critical : .warning,
                whatHappened: snap.mosTempC >= 65.0 && snap.cellTempC < 43.0 ? "电池保护板功率管（MOS）温度偏高" : "电池包内部电芯温度偏高",
                triggerParameter: String(format: "电芯 %.1f°C · 主板 MOS %.1f°C", snap.cellTempC, snap.mosTempC),
                severityDescription: isCritical ? "已逼近热保护断电上限，存在热损伤风险" : "高于理想工作温度区间（10°C~40°C），会加速循环老化",
                possibleCauses: [
                    "夏季阳光暴晒停放或刚结束长距离满把骑行后立即充电",
                    "连续长上坡、重载大电流放电导致内阻产热积聚",
                    "电池仓密闭不通风或大功率快充电流偏大"
                ],
                recommendedAction: "若正在充电请先断电，若在骑行请靠边停车休息，置于阴凉通风处自然散热降温；严禁向电池仓泼水降温。",
                rawFaultHex: snap.rawFaultHex,
                snapshotSummary: summary
            ))
        }

        if let minV = snap.minCellVoltage, minV < 2.85 {
            let isCritical = minV < 2.65
            let cellTag = cellExtremes.minIdx.map { "第 \(String(format: "%02d", $0)) 串" } ?? "最低单串"
            results.append(AnomalyEvent(
                id: UUID(),
                deviceId: snap.deviceId,
                deviceName: snap.deviceName,
                timestamp: snap.timestamp,
                category: .cellUndervoltage,
                severity: isCritical ? .critical : .warning,
                whatHappened: isCritical ? "单串电芯已逼近过放断电保护极限" : "单串电芯电压跌入放电末端陡降区",
                triggerParameter: String(format: "%@电压 %.3fV（总压 %.2fV）", cellTag, minV, snap.totalVoltage),
                severityDescription: isCritical ? "随时可能触发 BMS 欠压保护切断动力输出" : "剩余可用容量已极少，急加速易瞬间断电",
                possibleCauses: [
                    "电池电量即将耗尽，磷酸铁锂滑出 3.2V 平坦电压平台",
                    "个别弱势电芯容量偏小，在放电末端率先电压跳水"
                ],
                recommendedAction: "请柔和控制电门低速慢骑并尽快充电，避免满把急加速拉垮电压；切勿在欠压状态下长期搁置车辆。",
                rawFaultHex: snap.rawFaultHex,
                snapshotSummary: summary
            ))
        }

        if let maxV = snap.maxCellVoltage, maxV > 3.68 {
            let isCritical = maxV > 3.75
            let cellTag = cellExtremes.maxIdx.map { "第 \(String(format: "%02d", $0)) 串" } ?? "最高单串"
            results.append(AnomalyEvent(
                id: UUID(),
                deviceId: snap.deviceId,
                deviceName: snap.deviceName,
                timestamp: snap.timestamp,
                category: .cellOvervoltage,
                severity: isCritical ? .critical : .warning,
                whatHappened: "单串电芯电压超出磷酸铁锂常规满充上限",
                triggerParameter: String(format: "%@电压 %.3fV", cellTag, maxV),
                severityDescription: isCritical ? "已触及单串过充保护边界" : "充电末端局部单串电压冲顶偏高",
                possibleCauses: [
                    "误用输出电压偏高的非原装充电器（如三元锂或铅酸充电器）",
                    "电芯存在轻微失衡，充电末端个别电芯率先升至高压"
                ],
                recommendedAction: "请拔除充电器并核对充电器铭牌输出最高电压是否匹配本电池串数（15 串磷酸铁锂标准充电限制电压通常为 54.6V~54.75V）。",
                rawFaultHex: snap.rawFaultHex,
                snapshotSummary: summary
            ))
        }

        if let delta = snap.cellDeltaMV {
            let isResting = abs(snap.currentAmps) <= 0.5
            let isLoad = snap.currentAmps < -2.0
            let locHint: String = {
                if let minI = cellExtremes.minIdx, let maxI = cellExtremes.maxIdx {
                    return "（最高第 \(String(format: "%02d", maxI)) 串，最低第 \(String(format: "%02d", minI)) 串）"
                }
                return ""
            }()

            if isResting && delta >= 35 {
                let isWarn = delta >= 65
                results.append(AnomalyEvent(
                    id: UUID(),
                    deviceId: snap.deviceId,
                    deviceName: snap.deviceName,
                    timestamp: snap.timestamp,
                    category: .cellImbalance,
                    severity: isWarn ? .warning : .notice,
                    whatHappened: "静置状态下各串电芯电压一致性偏差偏大",
                    triggerParameter: "静置最大压差 \(delta) mV\(locHint)",
                    severityDescription: isWarn ? "木桶效应会导致实际可用续航缩水（受限于最低那一串）" : "存在轻度荷电态偏差，可通过满充均衡改善",
                    possibleCauses: [
                        "长期浅充浅放（未充到跳灯），未触发保护板高压末端被动均衡",
                        "个别串电芯自放电率偏高或容量开始分化"
                    ],
                    recommendedAction: "建议下一次充电时使用原装充电器完整充满，并在充电器转绿灯后再多浮充 30~40 分钟，让 BMS 被动均衡电路拉齐压差。",
                    rawFaultHex: snap.rawFaultHex,
                    snapshotSummary: summary
                ))
            } else if isLoad && delta >= 150 {
                let isCrit = delta >= 250
                results.append(AnomalyEvent(
                    id: UUID(),
                    deviceId: snap.deviceId,
                    deviceName: snap.deviceName,
                    timestamp: snap.timestamp,
                    category: .cellImbalance,
                    severity: isCrit ? .critical : .warning,
                    whatHappened: "骑行放电负载下出现明显动态压差掉队",
                    triggerParameter: String(format: "带载压差 %d mV · 放电电流 %.1fA%@", delta, snap.currentAmps, locHint),
                    severityDescription: isCrit ? "弱势单串内阻明显偏大，满把或爬坡极易提前触发断电" : "部分单串在大电流下压降偏大，建议关注衰减趋势",
                    possibleCauses: [
                        "最低电压所在串电芯出现老化、内阻上升或连接片接触阻抗增大",
                        "低温叠加低电量状态下大电流急加速"
                    ],
                    recommendedAction: "建议避免频繁满把急加速；若充满均衡后在中高电量骑行仍反复出现 >200mV 带载压差，可保存此记录在质保期内联系售后检测对应串电芯。",
                    rawFaultHex: snap.rawFaultHex,
                    snapshotSummary: summary
                ))
            }
        }

        return results.sorted { $0.severity.rank > $1.severity.rank }
    }

    /// 归档新异常：若 30 分钟冷却期内 124B 整页帧补齐了 60B 快帧缺失的具体串号（“第 XX 串”），原地升级现有记录不丢详情
    private func archiveNewAnomaliesIfNeeded(_ alerts: [AnomalyEvent]) {
        guard !alerts.isEmpty else { return }
        var changed = false
        for alert in alerts {
            let dedupKey = "\(alert.deviceId)_\(alert.category.rawValue)_\(alert.severity.rawValue)"
            let lastDate = lastAnomalyArchiveTimeByCategory[dedupKey] ?? .distantPast
            if alert.timestamp.timeIntervalSince(lastDate) >= 1800 {
                lastAnomalyArchiveTimeByCategory[dedupKey] = alert.timestamp
                anomalyHistory.insert(alert, at: 0)
                changed = true
            } else if alert.triggerParameter.contains("第 "),
                      let existingIdx = anomalyHistory.firstIndex(where: {
                          $0.deviceId == alert.deviceId
                              && $0.category == alert.category
                              && $0.severity == alert.severity
                              && !$0.triggerParameter.contains("第 ")
                      }) {
                anomalyHistory[existingIdx].triggerParameter = alert.triggerParameter
                anomalyHistory[existingIdx].snapshotSummary = alert.snapshotSummary
                changed = true
            }
        }
        if changed {
            if anomalyHistory.count > 200 {
                anomalyHistory = Array(anomalyHistory.prefix(200))
            }
            saveAnomalyHistory()
        }
    }

    // MARK: - 模拟器与多电池场景一键构建
    static func buildDebugSnapshot(for scenario: DebugSampleScenario, previous: BatterySnapshot?) -> BatterySnapshot {
        let now = Date()
        let activeDevId = previous?.deviceId ?? "SIMULATOR-FD9Y0449"
        let activeDevName = previous?.deviceName ?? "FD9Y0449"
        let activeSN = previous?.batterySN ?? "R017739B24G9YA304499"
        let activeRatedAh = previous?.effectiveRatedAh ?? 24.0

        switch scenario {
        case .healthyCommute:
            return BatterySnapshot.sampleFromRealCapture

        case .secondBatteryPack:
            return BatterySnapshot(
                deviceId: "SIMULATOR-FD8820",
                deviceName: "FD8820",
                batterySN: "R017739B20G9YB882011",
                socExact: 91.0,
                socPercent: 91,
                sohPercent: 100.0,
                totalVoltage: 50.16,
                currentAmps: 0.00,
                remainingAh: 18.20,
                ratedAh: 20.0,
                cellTempC: 19.5,
                mosTempC: 20.0,
                maxCellVoltage: 3.345,
                minCellVoltage: 3.343,
                hasHardwareFault: false,
                cycleCount: 6,
                cellCount: 15,
                cellVoltages: [
                    3.344, 3.345, 3.344, 3.344, 3.343,
                    3.344, 3.345, 3.344, 3.344, 3.343,
                    3.344, 3.344, 3.345, 3.344, 3.343
                ],
                rawFaultHex: nil,
                timestamp: now
            )

        case .winterLowBattery:
            return BatterySnapshot(
                deviceId: activeDevId,
                deviceName: activeDevName,
                batterySN: activeSN,
                socExact: 17.2,
                socPercent: 17,
                sohPercent: 100.0,
                totalVoltage: 47.55,
                currentAmps: -6.40,
                remainingAh: (activeRatedAh * 0.172),
                ratedAh: activeRatedAh,
                cellTempC: 2.5,
                mosTempC: 5.0,
                maxCellVoltage: 3.182,
                minCellVoltage: 3.140,
                hasHardwareFault: false,
                cycleCount: previous?.cycleCount ?? 15,
                cellCount: 15,
                cellVoltages: [
                    3.175, 3.172, 3.182, 3.170, 3.168,
                    3.174, 3.140, 3.171, 3.173, 3.176,
                    3.169, 3.172, 3.175, 3.170, 3.168
                ],
                rawFaultHex: nil,
                timestamp: now
            )

        case .cellWeakAndFault:
            return BatterySnapshot(
                deviceId: activeDevId,
                deviceName: activeDevName,
                batterySN: activeSN,
                socExact: 24.0,
                socPercent: 24,
                sohPercent: 96.0,
                totalVoltage: 46.35,
                currentAmps: -13.50,
                remainingAh: (activeRatedAh * 0.24),
                ratedAh: activeRatedAh,
                cellTempC: 26.0,
                mosTempC: 34.5,
                maxCellVoltage: 3.128,
                minCellVoltage: 2.745,
                hasHardwareFault: true,
                cycleCount: 186,
                cellCount: 15,
                cellVoltages: [
                    3.120, 3.118, 3.128, 3.115, 3.112,
                    3.119, 2.745, 3.116, 3.114, 3.121,
                    3.117, 3.115, 3.120, 3.116, 3.114
                ],
                rawFaultHex: "0004000000000000",
                timestamp: now
            )

        case .subZeroCharging:
            return BatterySnapshot(
                deviceId: activeDevId,
                deviceName: activeDevName,
                batterySN: activeSN,
                socExact: 35.0,
                socPercent: 35,
                sohPercent: 100.0,
                totalVoltage: 51.20,
                currentAmps: 3.45,
                remainingAh: (activeRatedAh * 0.35),
                ratedAh: activeRatedAh,
                cellTempC: -1.5,
                mosTempC: 1.0,
                maxCellVoltage: 3.418,
                minCellVoltage: 3.408,
                hasHardwareFault: false,
                cycleCount: previous?.cycleCount ?? 15,
                cellCount: 15,
                cellVoltages: Array(repeating: 3.413, count: 15),
                rawFaultHex: nil,
                timestamp: now
            )

        case .overnightFullChargeJump:
            return BatterySnapshot(
                deviceId: activeDevId,
                deviceName: activeDevName,
                batterySN: activeSN,
                socExact: 99.5,
                socPercent: 100,
                sohPercent: 100.0,
                totalVoltage: 51.75,
                currentAmps: 0.00,
                remainingAh: (activeRatedAh * 0.995),
                ratedAh: activeRatedAh,
                cellTempC: 19.0,
                mosTempC: 19.5,
                maxCellVoltage: 3.452,
                minCellVoltage: 3.448,
                hasHardwareFault: false,
                cycleCount: (previous?.cycleCount ?? 15) + 1,
                cellCount: 15,
                cellVoltages: Array(repeating: 3.450, count: 15),
                rawFaultHex: nil,
                timestamp: now
            )
        }
    }

    // MARK: - 本地持久化读写与旧版单锚点无损迁移
    private func fileURL(_ name: String) -> URL? {
        SharedSnapshotStore.appDataDirectory()?.appendingPathComponent(name)
    }

    private func loadAllArchives() {
        let decoder = JSONDecoder()
        if let url = fileURL(anomaliesFileName),
           let data = try? Data(contentsOf: url),
           let list = try? decoder.decode([AnomalyEvent].self, from: data) {
            anomalyHistory = list
        }
        if let url = fileURL(ledgerFileName),
           let data = try? Data(contentsOf: url),
           let list = try? decoder.decode([ChargingRecord].self, from: data) {
            chargingLedger = list
        }
        if let url = fileURL(healthFileName),
           let data = try? Data(contentsOf: url),
           let list = try? decoder.decode([BatteryHealthSample].self, from: data) {
            healthSamples = list
        }

        if let mapURL = fileURL(anchorsMapFileName),
           let data = try? Data(contentsOf: mapURL),
           let dict = try? decoder.decode([String: BatterySnapshot].self, from: data) {
            anchorsByDevice = dict
        } else if let legacyURL = fileURL(legacyAnchorFileName),
                  let data = try? Data(contentsOf: legacyURL),
                  let legacySnap = try? decoder.decode(BatterySnapshot.self, from: data) {
            anchorsByDevice = [legacySnap.deviceId: legacySnap]
            saveAnchors()
        }
    }

    private func saveAnomalyHistory() {
        guard let url = fileURL(anomaliesFileName),
              let data = try? JSONEncoder().encode(anomalyHistory) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveChargingLedger() {
        guard let url = fileURL(ledgerFileName),
              let data = try? JSONEncoder().encode(chargingLedger) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveHealthSamples() {
        guard let url = fileURL(healthFileName),
              let data = try? JSONEncoder().encode(healthSamples) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveAnchor(_ snap: BatterySnapshot) {
        anchorsByDevice[snap.deviceId] = snap
        saveAnchors()
    }

    private func saveAnchors() {
        guard let url = fileURL(anchorsMapFileName),
              let data = try? JSONEncoder().encode(anchorsByDevice) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func removeAnchor(for deviceId: String) {
        anchorsByDevice.removeValue(forKey: deviceId)
        liveTrackersByDevice.removeValue(forKey: deviceId)
        saveAnchors()
    }

    func mergeImportedArchives(anomalies: [AnomalyEvent]?,
                               ledger: [ChargingRecord]?,
                               health: [BatteryHealthSample]?) {
        if let anomalies = anomalies {
            let existing = Set(anomalyHistory.map(\.id))
            for item in anomalies where !existing.contains(item.id) {
                anomalyHistory.append(item)
            }
            anomalyHistory.sort { $0.timestamp > $1.timestamp }
            saveAnomalyHistory()
        }
        if let ledger = ledger {
            let existing = Set(chargingLedger.map(\.id))
            for item in ledger where !existing.contains(item.id) {
                chargingLedger.append(item)
            }
            chargingLedger.sort { $0.endTime > $1.endTime }
            saveChargingLedger()
        }
        if let health = health {
            let existingKeys = Set(healthSamples.map { "\($0.deviceId)_\($0.dayKey)" })
            for item in health where !existingKeys.contains("\(item.deviceId)_\(item.dayKey)") {
                healthSamples.append(item)
            }
            healthSamples.sort { $0.dayKey > $1.dayKey }
            saveHealthSamples()
        }
    }
}
