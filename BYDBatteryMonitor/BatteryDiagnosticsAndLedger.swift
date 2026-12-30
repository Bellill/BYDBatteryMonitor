import Foundation
import Combine

// MARK: - 1. 五要素电池异常诊断与“黑匣子”历史档案模型
nonisolated enum AnomalySeverity: String, Codable, Equatable, Sendable {
    case critical = "critical"   // 严重告警（需立即停止充电或低速靠边检查）
    case warning  = "warning"    // 异常注意（影响续航或寿命，建议近期处理）
    case notice   = "notice"     // 养护提示（如静置压差轻度偏大，建议满充均衡）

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

    // 五要素结构化解释
    let whatHappened: String            // 1. 发生了什么
    let triggerParameter: String        // 2. 哪个参数异常及具体数值
    let severityDescription: String     // 3. 异常程度如何
    let possibleCauses: [String]        // 4. 可能的原因是什么
    let recommendedAction: String       // 5. 车主应该采取什么安全行动

    let rawFaultHex: String?
    let snapshotSummary: String
    var isAcknowledged: Bool = false
}

// MARK: - 2. 在线 + 离线双模充电历史账本模型
nonisolated struct ChargingRecord: Codable, Identifiable, Equatable, Sendable {
    nonisolated enum Source: String, Codable, Equatable, Sendable {
        case liveBLE = "live_ble"                   // 蓝牙在线实时监测归档
        case offlineInferred = "offline_inferred"   // 离车充电后重连正向容量跳变推算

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
    let estimatedChargedWh: Double      // 算法估算充入能量 (Wh)
    let peakChargingWatts: Double?      // 仅在线监测有值
    let avgChargingAmps: Double?        // 仅在线监测有值
    let maxCellTempC: Double?           // 仅在线监测有值
    let isFullBalanced: Bool            // 结束时是否达到满充均衡条件
}

// MARK: - 3. 长期电池健康与双轨容量/压差每日采样模型
nonisolated struct BatteryHealthSample: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let deviceId: String
    let dayKey: String                  // 格式 "yyyy-MM-dd"，每天归档并更新一条代表样本
    var timestamp: Date
    var bmsReportedSOH: Double?         // [BMS 原始值] 保护板上报健康度
    var bmsCycleCount: Int?             // [BMS 原始值] 保护板上报循环次数
    var ratedAh: Double
    var estimatedFullCapacityAh: Double?// [算法估算值] 仅在连续充/放 ΔSOC >= 50% 时反推记录
    var restingCellDeltaMV: Int?        // 静置状态最大单串压差 (mV)
    var maxLoadCellDeltaMV: Int?        // 放电带载状态最大单串压差 (mV)
    var minLoadVoltage: Double?         // 当日最低带载总电压 (V)
    var cellTempC: Double
}

// MARK: - 4. 调试与回归测试场景夹具（供模拟器或无车环境一键验收全部功能）
nonisolated enum DebugSampleScenario: String, CaseIterable, Identifiable, Sendable {
    case healthyCommute = "常规健康静置 (76.5%)"
    case winterLowBattery = "冬季低温低电 (17.2% · 2.5°C)"
    case cellWeakAndFault = "单串掉队欠压 + BMS 故障码"
    case subZeroCharging  = "零下低温充电告警 (-1.5°C)"
    case overnightFullChargeJump = "模拟隔夜离线充满跳变 (-> 99.5%)"

    var id: String { rawValue }
}

// MARK: - 5. 电池智能诊断、充电账本与健康档案中心
@MainActor
final class BatteryIntelligenceCenter: ObservableObject {
    static let shared = BatteryIntelligenceCenter()

    @Published var activeAnomalies: [AnomalyEvent] = []
    @Published var anomalyHistory: [AnomalyEvent] = []
    @Published var chargingLedger: [ChargingRecord] = []
    @Published var healthSamples: [BatteryHealthSample] = []
    @Published var recentOfflineChargeNotice: ChargingRecord? = nil

    /// 最近一次识别到补能（在线或离线）的时间戳，供骑行管理器排除中途补电样本污染
    @Published private(set) var lastChargeDetectedAt: Date = .distantPast

    // 在线充电实时跟踪缓存
    private struct LiveChargeTracker {
        let startSnap: BatterySnapshot
        var latestSnap: BatterySnapshot
        var peakWatts: Double
        var ampSum: Double
        var sampleCount: Int
        var maxTempC: Double
        var quietTickCount: Int
    }
    private var liveTracker: LiveChargeTracker?
    private var lastPersistedAnchor: BatterySnapshot?
    private var lastAnomalyArchiveTimeByCategory: [String: Date] = [:]

    private let anomaliesFileName = "anomaly_events.json"
    private let ledgerFileName    = "charging_ledger.json"
    private let healthFileName    = "health_samples.json"
    private let anchorFileName    = "last_ledger_anchor.json"

    init() {
        loadAllArchives()
        if let cached = SharedSnapshotStore.load() {
            activeAnomalies = Self.evaluateAnomalies(for: cached)
        }
    }

    // MARK: - 核心入口：处理每次收到的 BMS 快照
    func processIncomingSnapshot(_ snap: BatterySnapshot, isFullPage: Bool) {
        // 1) 实时评估当前五要素异常状态并按冷却窗口归档至黑匣子
        let currentAlerts = Self.evaluateAnomalies(for: snap)
        activeAnomalies = currentAlerts
        archiveNewAnomaliesIfNeeded(currentAlerts)

        // 2) 更新在线/离线双模充电账本与深充容量估算
        var deepEstimatedCapacityAh: Double? = nil
        if let cap = processChargingAndJumpDetection(snap) {
            deepEstimatedCapacityAh = cap
        }

        // 3) 完整 124B 页同步时更新每日健康与压差采样档案
        if isFullPage {
            updateDailyHealthSample(with: snap, newlyEstimatedCapacityAh: deepEstimatedCapacityAh)
        }
    }

    func acknowledgeAnomaly(_ id: UUID) {
        if let idx = anomalyHistory.firstIndex(where: { $0.id == id }) {
            anomalyHistory[idx].isAcknowledged = true
            saveAnomalyHistory()
        }
        if let activeIdx = activeAnomalies.firstIndex(where: { $0.id == id }) {
            activeAnomalies[activeIdx].isAcknowledged = true
        }
    }

    func clearRecentOfflineChargeNotice() {
        recentOfflineChargeNotice = nil
    }

    func deleteChargingRecord(_ record: ChargingRecord) {
        chargingLedger.removeAll { $0.id == record.id }
        saveChargingLedger()
    }

    func clearAcknowledgedAnomalies() {
        anomalyHistory.removeAll { $0.isAcknowledged }
        saveAnomalyHistory()
    }

    /// 最新估算出的实测满电可用容量（取最近 3 次有效深充/放估算均值）
    func latestEstimatedFullCapacityAh(for deviceId: String? = nil) -> (capacityAh: Double, sampleCount: Int)? {
        let filtered = healthSamples.filter { sample in
            sample.estimatedFullCapacityAh != nil && (deviceId == nil || sample.deviceId == deviceId)
        }
        let recentCaps = filtered.prefix(3).compactMap(\.estimatedFullCapacityAh)
        guard !recentCaps.isEmpty else { return nil }
        let avg = recentCaps.reduce(0.0, +) / Double(recentCaps.count)
        return (avg, filtered.count)
    }

    // MARK: - 在线充电跟踪与离线容量正向跳变检测
    private func processChargingAndJumpDetection(_ snap: BatterySnapshot) -> Double? {
        var estimatedCapFromCharge: Double? = nil

        // 分支 A：当前处于正向充电电流状态 (> +0.30A)
        if snap.currentAmps > 0.30 {
            lastChargeDetectedAt = snap.timestamp
            if var tracker = liveTracker, tracker.startSnap.deviceId == snap.deviceId {
                tracker.latestSnap = snap
                tracker.peakWatts = max(tracker.peakWatts, snap.powerWatts)
                tracker.ampSum += snap.currentAmps
                tracker.sampleCount += 1
                tracker.maxTempC = max(tracker.maxTempC, snap.cellTempC)
                tracker.quietTickCount = 0
                liveTracker = tracker
            } else {
                // 若插电前已有更低的离车锚点快照，以离车锚点作为充电起点以免漏算插电前几分钟
                let baseStart: BatterySnapshot
                if let anchor = lastPersistedAnchor,
                   anchor.deviceId == snap.deviceId,
                   snap.remainingAh >= anchor.remainingAh,
                   snap.timestamp.timeIntervalSince(anchor.timestamp) < 86400 * 3 {
                    baseStart = anchor
                } else {
                    baseStart = snap
                }
                liveTracker = LiveChargeTracker(
                    startSnap: baseStart,
                    latestSnap: snap,
                    peakWatts: snap.powerWatts,
                    ampSum: snap.currentAmps,
                    sampleCount: 1,
                    maxTempC: snap.cellTempC,
                    quietTickCount: 0
                )
            }

            // 在恒流充电段（SOC < 88%）自学习常用充电器电流
            if (snap.socExact ?? 0) < 88.0 && snap.currentAmps >= 1.0 {
                var care = LiFePO4CareStore.load()
                if let prevA = care.typicalChargerAmps {
                    care.typicalChargerAmps = prevA * 0.8 + snap.currentAmps * 0.2
                } else {
                    care.typicalChargerAmps = snap.currentAmps
                }
                LiFePO4CareStore.save(care)
            }
            return nil
        }

        // 分支 B：当前无充电电流，检查是否有正在收尾的在线充电会话
        if var tracker = liveTracker {
            tracker.quietTickCount += 1
            liveTracker = tracker
            if tracker.quietTickCount >= 2 {
                let deltaAh = max(snap.remainingAh, tracker.latestSnap.remainingAh) - tracker.startSnap.remainingAh
                if deltaAh >= 0.40 {
                    let endSnap = snap.remainingAh >= tracker.latestSnap.remainingAh ? snap : tracker.latestSnap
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
                    estimatedCapFromCharge = Self.estimateCapacityFromCharge(startSnap: tracker.startSnap, endSnap: endSnap, chargedAh: deltaAh)
                }
                liveTracker = nil
                saveAnchor(snap)
                return estimatedCapFromCharge
            }
        }

        // 分支 C：离线补能跳变检测（例如昨晚未开 App 充电，次日连车发现剩余容量显著增加 >= 1.5 Ah）
        if let anchor = lastPersistedAnchor, anchor.deviceId == snap.deviceId {
            let deltaAh = snap.remainingAh - anchor.remainingAh
            if deltaAh >= 1.50 {
                lastChargeDetectedAt = snap.timestamp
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
                    var care = LiFePO4CareStore.load()
                    care.lastFullChargeDate = snap.timestamp
                    LiFePO4CareStore.save(care)
                }
                estimatedCapFromCharge = Self.estimateCapacityFromCharge(startSnap: anchor, endSnap: snap, chargedAh: deltaAh)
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
        let rated = endSnap.ratedAh > 1.0 ? endSnap.ratedAh : 24.0
        let s0 = startSnap.socExact ?? ((startSnap.remainingAh / rated) * 100.0)
        let s1 = endSnap.socExact ?? ((endSnap.remainingAh / rated) * 100.0)
        // 磷酸铁锂充电阶段平均充入电压平台约 3.38V/串（15 串约 50.7V）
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

    /// 当单次连续补能跨度 ΔSOC >= 50% 时，利用 ΔAh / (ΔSOC/100) 反推当前电池实际可用总容量
    private static func estimateCapacityFromCharge(startSnap: BatterySnapshot, endSnap: BatterySnapshot, chargedAh: Double) -> Double? {
        guard let s0 = startSnap.socExact, let s1 = endSnap.socExact else { return nil }
        let deltaSOC = s1 - s0
        guard deltaSOC >= 50.0, chargedAh >= 5.0 else { return nil }
        let inferredFullAh = chargedAh / (deltaSOC / 100.0)
        let rated = endSnap.ratedAh > 1.0 ? endSnap.ratedAh : 24.0
        // 过滤传感器异常离群值（合理物理区间：额定容量的 45% ~ 112%）
        guard inferredFullAh >= rated * 0.45 && inferredFullAh <= rated * 1.12 else { return nil }
        return inferredFullAh
    }

    // MARK: - 每日健康快照归档
    private func updateDailyHealthSample(with snap: BatterySnapshot, newlyEstimatedCapacityAh: Double?) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let todayKey = df.string(from: snap.timestamp)

        let isResting = abs(snap.currentAmps) <= 0.35
        let isUnderLoad = snap.currentAmps < -2.0
        let delta = snap.cellDeltaMV

        if let idx = healthSamples.firstIndex(where: { $0.deviceId == snap.deviceId && $0.dayKey == todayKey }) {
            var item = healthSamples[idx]
            item.timestamp = snap.timestamp
            if let soh = snap.sohPercent { item.bmsReportedSOH = soh }
            if let cyc = snap.cycleCount { item.bmsCycleCount = cyc }
            if let estCap = newlyEstimatedCapacityAh { item.estimatedFullCapacityAh = estCap }
            if isResting, let d = delta {
                item.restingCellDeltaMV = min(item.restingCellDeltaMV ?? d, d)
            }
            if isUnderLoad, let d = delta {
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
                ratedAh: snap.ratedAh > 1.0 ? snap.ratedAh : 24.0,
                estimatedFullCapacityAh: newlyEstimatedCapacityAh,
                restingCellDeltaMV: isResting ? delta : nil,
                maxLoadCellDeltaMV: isUnderLoad ? delta : nil,
                minLoadVoltage: isUnderLoad ? snap.totalVoltage : nil,
                cellTempC: snap.cellTempC
            )
            healthSamples.insert(sample, at: 0)
            if healthSamples.count > 365 {
                healthSamples = Array(healthSamples.prefix(365))
            }
        }
        saveHealthSamples()
    }

    // MARK: - 五要素结构化异常诊断规则引擎（严格基于磷酸铁锂电芯物理边界与只读安全建议）
    static func evaluateAnomalies(for snap: BatterySnapshot) -> [AnomalyEvent] {
        var results: [AnomalyEvent] = []
        let summary = String(
            format: "SOC %.1f%% · 总压 %.2fV · 电流 %+.2fA · 电芯 %.1f°C · 压差 %d mV",
            snap.socExact ?? 0,
            snap.totalVoltage,
            snap.currentAmps,
            snap.cellTempC,
            snap.cellDeltaMV ?? 0
        )

        // 定位最高与最低电芯串号辅助函数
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

        // 1. BMS 原始保护寄存器硬件告警 (bytes[4..<12])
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

        // 2. 磷酸铁锂零度低温充电析锂告警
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

        // 3. 电芯或保护板 MOS 高温预警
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

        // 4. 单体电芯欠压预警（磷酸铁锂 < 2.85V 已脱离平台区陡降）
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

        // 5. 单体电芯过压预警（磷酸铁锂常规满充截止约 3.65V）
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

        // 6. 单体一致性压差预警（严格区分静置态与大电流带载态）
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

    // MARK: - 异常去重落盘（同一设备同一类别告警 30 分钟内不重复刷屏历史库）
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
            }
        }
        if changed {
            if anomalyHistory.count > 200 {
                anomalyHistory = Array(anomalyHistory.prefix(200))
            }
            saveAnomalyHistory()
        }
    }

    // MARK: - 模拟器与自检场景一键构建
    static func buildDebugSnapshot(for scenario: DebugSampleScenario, previous: BatterySnapshot?) -> BatterySnapshot {
        let now = Date()
        switch scenario {
        case .healthyCommute:
            return BatterySnapshot.sampleFromRealCapture

        case .winterLowBattery:
            return BatterySnapshot(
                deviceId: "SIMULATOR-FD9Y0449",
                deviceName: "FD9Y0449",
                batterySN: "R017739B24G9YA304499",
                socExact: 17.2,
                socPercent: 17,
                sohPercent: 100.0,
                totalVoltage: 47.55,
                currentAmps: -6.40,
                remainingAh: 4.13,
                ratedAh: 24.0,
                cellTempC: 2.5,
                mosTempC: 5.0,
                maxCellVoltage: 3.182,
                minCellVoltage: 3.140,
                hasHardwareFault: false,
                cycleCount: 15,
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
                deviceId: "SIMULATOR-FD9Y0449",
                deviceName: "FD9Y0449",
                batterySN: "R017739B24G9YA304499",
                socExact: 24.0,
                socPercent: 24,
                sohPercent: 96.0,
                totalVoltage: 46.35,
                currentAmps: -13.50,
                remainingAh: 5.76,
                ratedAh: 24.0,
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
                deviceId: "SIMULATOR-FD9Y0449",
                deviceName: "FD9Y0449",
                batterySN: "R017739B24G9YA304499",
                socExact: 35.0,
                socPercent: 35,
                sohPercent: 100.0,
                totalVoltage: 51.20,
                currentAmps: 3.45,
                remainingAh: 8.40,
                ratedAh: 24.0,
                cellTempC: -1.5,
                mosTempC: 1.0,
                maxCellVoltage: 3.418,
                minCellVoltage: 3.408,
                hasHardwareFault: false,
                cycleCount: 15,
                cellCount: 15,
                cellVoltages: Array(repeating: 3.413, count: 15),
                rawFaultHex: nil,
                timestamp: now
            )

        case .overnightFullChargeJump:
            let devId = previous?.deviceId ?? "SIMULATOR-FD9Y0449"
            let devName = previous?.deviceName ?? "FD9Y0449"
            return BatterySnapshot(
                deviceId: devId,
                deviceName: devName,
                batterySN: previous?.batterySN ?? "R017739B24G9YA304499",
                socExact: 99.5,
                socPercent: 100,
                sohPercent: 100.0,
                totalVoltage: 51.75,
                currentAmps: 0.00,
                remainingAh: 23.88,
                ratedAh: 24.0,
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

    // MARK: - 本地持久化读写与整包备份导入支持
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
        if let url = fileURL(anchorFileName),
           let data = try? Data(contentsOf: url),
           let snap = try? decoder.decode(BatterySnapshot.self, from: data) {
            lastPersistedAnchor = snap
        }
    }

    private func saveAnomalyHistory() {
        guard let url = fileURL(anomaliesFileName),
              let data = try? JSONEncoder().encode(anomalyHistory) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func saveChargingLedger() {
        guard let url = fileURL(ledgerFileName),
              let data = try? JSONEncoder().encode(chargingLedger) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func saveHealthSamples() {
        guard let url = fileURL(healthFileName),
              let data = try? JSONEncoder().encode(healthSamples) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func saveAnchor(_ snap: BatterySnapshot) {
        lastPersistedAnchor = snap
        guard let url = fileURL(anchorFileName),
              let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: url, options: .atomic)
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
