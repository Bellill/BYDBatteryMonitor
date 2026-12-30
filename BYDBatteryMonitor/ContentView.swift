import SwiftUI
import MapKit
import Charts
import UniformTypeIdentifiers

// MARK: - 视觉主题与通用卡片修饰器
enum ConsumerTheme {
    static let emeraldStart = Color(red: 0.07, green: 0.72, blue: 0.48)
    static let emeraldEnd   = Color(red: 0.04, green: 0.50, blue: 0.48)

    static let chargeStart  = Color(red: 0.12, green: 0.62, blue: 0.96)
    static let chargeEnd    = Color(red: 0.16, green: 0.38, blue: 0.88)

    static let warnStart    = Color(red: 0.96, green: 0.58, blue: 0.14)
    static let warnEnd      = Color(red: 0.88, green: 0.32, blue: 0.22)

    static let faultStart   = Color(red: 0.90, green: 0.22, blue: 0.24)
    static let faultEnd     = Color(red: 0.70, green: 0.12, blue: 0.18)

    static func heroGradient(for snap: BatterySnapshot?, prefs: VehiclePreferences) -> LinearGradient {
        guard let snap = snap else {
            return LinearGradient(
                colors: [Color(red: 0.24, green: 0.28, blue: 0.35), Color(red: 0.15, green: 0.18, blue: 0.24)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        if snap.hasHardwareFault || snap.isSubZeroChargingHazard {
            return LinearGradient(colors: [faultStart, faultEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if snap.currentAmps > 0.25 {
            return LinearGradient(colors: [chargeStart, chargeEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if (snap.socExact ?? 0) <= prefs.lowBatteryWarningPercent {
            return LinearGradient(colors: [warnStart, warnEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        return LinearGradient(colors: [emeraldStart, emeraldEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func accentColor(for snap: BatterySnapshot?, prefs: VehiclePreferences) -> Color {
        guard let snap = snap else { return emeraldStart }
        if snap.hasHardwareFault || snap.isSubZeroChargingHazard { return faultStart }
        if snap.currentAmps > 0.25 { return chargeStart }
        if (snap.socExact ?? 0) <= prefs.lowBatteryWarningPercent { return warnStart }
        return emeraldStart
    }

    static func severityColor(_ severity: AnomalySeverity) -> Color {
        switch severity {
        case .critical: return .red
        case .warning:  return .orange
        case .notice:   return .teal
        }
    }
}

struct SoftCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .shadow(color: Color.black.opacity(0.04), radius: 10, x: 0, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.primary.opacity(0.05), lineWidth: 0.8)
            )
    }
}

extension View {
    func consumerCard() -> some View {
        modifier(SoftCardModifier())
    }
}

// MARK: - 4-Tab 智能电池管家主视图
struct ContentView: View {
    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared

    @State private var selectedTab: Int = 0
    @State private var healthSubTab: Int = 0   // 0: 电池健康, 1: 充电账本, 2: 异常档案
    @State private var rideSubTab: Int = 0     // 0: 实时码表, 1: 行程足迹

    @State private var prefs: VehiclePreferences = VehiclePreferencesStore.load()
    @State private var mapCamera: MapCameraPosition = .userLocation(fallback: .automatic)

    @State private var showScannerSheet = false
    @State private var showFullScreenMap = false
    @State private var showOdometerAlert = false
    @State private var odometerInput = ""
    @State private var showFinishConfirm = false
    @State private var showAllCellsDetail = false
    @State private var selectedAnomalyDetail: AnomalyEvent? = nil

    var body: some View {
        TabView(selection: $selectedTab) {
            batteryOverviewHomeTab
                .tabItem {
                    Label("电池总览", systemImage: "bolt.batteryblock.fill")
                }
                .tag(0)

            healthAndChargingTab
                .tabItem {
                    Label("健康与充电", systemImage: "heart.text.square.fill")
                }
                .badge(intel.activeAnomalies.isEmpty ? 0 : intel.activeAnomalies.count)
                .tag(1)

            rideAndFootprintsTab
                .tabItem {
                    Label(ride.isRecording ? "骑行中" : "骑行统计", systemImage: "bicycle")
                }
                .tag(2)

            stewardToolsTab
                .tabItem {
                    Label("管家工具", systemImage: "slider.horizontal.3")
                }
                .tag(3)
        }
        .tint(ConsumerTheme.emeraldStart)
        .onAppear {
            prefs = VehiclePreferencesStore.load()
            ride.requestLocationAndRefreshWeather()
        }
        .onChange(of: prefs) { _, updated in
            VehiclePreferencesStore.save(updated)
        }
        .sheet(isPresented: $showScannerSheet) {
            BatteryScannerSheet()
        }
        .sheet(item: $selectedAnomalyDetail) { event in
            AnomalyDetailSheet(event: event) {
                intel.acknowledgeAnomaly(event.id)
            }
        }
        .fullScreenCover(isPresented: $showFullScreenMap) {
            FullScreenRideMapView(
                ride: ride,
                snapshot: ble.latestSnapshot,
                prefs: prefs,
                mapCamera: $mapCamera
            )
        }
    }

    // =========================================================================
    // MARK: - Tab 0: 电池总览（默认首页 —— 3 秒看清电量、新鲜度、续航区间与异常）
    // =========================================================================
    private var batteryOverviewHomeTab: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    homeTopBar

                    if let offlineRecord = intel.recentOfflineChargeNotice {
                        offlineChargeRecognizedBanner(offlineRecord)
                    }

                    if let topAlert = intel.activeAnomalies.first {
                        activeAnomalyBanner(topAlert, totalCount: intel.activeAnomalies.count)
                    }

                    if let snap = ble.latestSnapshot {
                        let refSpeed = ride.lifetimeStats.lastAvgSpeedKmh > 5 ? ride.lifetimeStats.lastAvgSpeedKmh : 22.0
                        let prediction = RangePredictionEngine.predict(
                            snapshot: snap,
                            prefs: prefs,
                            care: charging.careState,
                            referenceAvgSpeedKmh: refSpeed
                        )

                        batteryHeroDecisionCard(snap: snap, prediction: prediction)

                        if let session = charging.activeSession {
                            chargingCountdownCard(session)
                        }

                        coreElectricalVitalsGrid(snap: snap, prediction: prediction)
                        cellEqualizerCard(snap)
                    } else {
                        friendlyEmptyBatteryCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var homeTopBar: some View {
        HStack(spacing: 10) {
            Button {
                if ble.boundDeviceUUIDString == nil || ble.isConnected {
                    showScannerSheet = true
                } else {
                    ble.manualRefreshNow()
                }
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill((ble.isConnected ? Color.green : Color.orange).opacity(0.20))
                            .frame(width: 22, height: 22)
                        Circle()
                            .fill(ble.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ble.latestSnapshot?.displayTitle(prefs: prefs) ?? prefs.vehicleNickname)
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(.primary)
                        HStack(spacing: 4) {
                            Text(ble.isConnected ? "蓝牙在线" : (ble.boundDeviceUUIDString == nil ? "点此搜索并绑定电池" : "未在车旁 · 点此重连"))
                            if ble.isConnected, let rssi = ble.currentRSSI {
                                Text("(\(rssi)dBm)")
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                ride.requestLocationAndRefreshWeather()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: ride.weatherSymbol)
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    if let temp = ride.outdoorTempC {
                        Text(String(format: "%.1f°C · %@", temp, ride.weatherText))
                            .font(.system(.caption, design: .rounded, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(ride.weatherText == "--" ? "获取天气" : ride.weatherText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            Button {
                showScannerSheet = true
            } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                    .frame(width: 34, height: 34)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    private func offlineChargeRecognizedBanner(_ rec: ChargingRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.badge.checkmark.fill")
                .font(.title3)
                .foregroundStyle(ConsumerTheme.chargeStart)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "已自动识别离车充电 +%.1f Ah（约 %.2f 度电）", rec.chargedAh, rec.estimatedChargedWh / 1000.0))
                    .font(.system(.caption, design: .rounded, weight: .bold))
                Text(String(format: "电量由 %.0f%% 补至 %.0f%% · 已自动归档至充电账本", rec.startSOC, rec.endSOC))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("查看") {
                intel.clearRecentOfflineChargeNotice()
                healthSubTab = 1
                selectedTab = 1
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(ConsumerTheme.chargeStart)

            Button {
                intel.clearRecentOfflineChargeNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(13)
        .consumerCard()
    }

    private func activeAnomalyBanner(_ top: AnomalyEvent, totalCount: Int) -> some View {
        let color = ConsumerTheme.severityColor(top.severity)
        return Button {
            selectedAnomalyDetail = top
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.20))
                        .frame(width: 38, height: 38)
                    Image(systemName: top.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(top.severity.label)
                            .font(.system(size: 10, weight: .heavy))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.22), in: Capsule())
                        if totalCount > 1 {
                            Text("共 \(totalCount) 项异常")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white)

                    Text(top.whatHappened)
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)

                    Text("\(top.triggerParameter) · 点击查看原因与安全处理建议")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(14)
            .background(
                LinearGradient(
                    colors: [color, color.opacity(0.82)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func batteryHeroDecisionCard(snap: BatterySnapshot, prediction: RangePredictionResult) -> some View {
        TimelineView(.periodic(from: .now, by: 30.0)) { context in
            let now = context.date
            let freshness = snap.freshness(isConnected: ble.isConnected, now: now)
            let soc = snap.socExact ?? 0

            ZStack(alignment: .topTrailing) {
                Circle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: 180, height: 180)
                    .offset(x: 55, y: -65)

                VStack(alignment: .leading, spacing: 15) {
                    // 第一行：数据新鲜度标签 + 相对更新时间 + 立即刷新按钮
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(freshness == .live ? Color.green : (freshness.isStaleForDisplay ? Color.yellow : Color.white))
                                .frame(width: 7, height: 7)
                            Text(freshness.badgeText)
                                .font(.system(size: 11, weight: .heavy))
                            Text("·")
                            if freshness == .live {
                                Text("3秒实时同步")
                                    .font(.system(size: 11, weight: .medium))
                            } else {
                                Text("\(snap.timestamp, style: .relative)前 (\(snap.timestamp.formatted(date: .omitted, time: .shortened)))")
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(freshness.isStaleForDisplay ? 0.26 : 0.16), in: Capsule())

                        Spacer()

                        Button {
                            ble.manualRefreshNow()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .bold))
                                Text(ble.isConnected ? "刷新" : "重连")
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    // 第二行：大字精确电量 SOC + 右侧智能续航预测与区间
                    HStack(alignment: .lastTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snap.friendlyStateText)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(String(format: "%.1f", soc))
                                    .font(.system(size: 54, weight: .heavy, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                Text("%")
                                    .font(.title2.bold())
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            HStack(spacing: 4) {
                                Text("可信度:\(prediction.confidenceLevel.rawValue)")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Color.white.opacity(0.20), in: Capsule())
                                Text("约可骑 \(prediction.estimatedRideMinutes) 分钟")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.86))
                            }
                            .foregroundStyle(.white)

                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("预计")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                Text("\(prediction.expectedKm)")
                                    .font(.system(size: 36, weight: .heavy, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                Text("km")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.88))
                            }

                            Text("区间 \(prediction.conservativeKm) ~ \(prediction.ecoKm) km（保守~省电）")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }

                    // 第三行：电量线性进度槽
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.black.opacity(0.20))
                            Capsule()
                                .fill(Color.white)
                                .frame(width: geo.size.width * min(max(soc / 100.0, 0.04), 1.0))
                        }
                    }
                    .frame(height: 9)

                    // 第四行：日常通勤往返够用性评估 + 预测依据透明说明
                    VStack(alignment: .leading, spacing: 6) {
                        if prediction.commuteDistanceKm >= 1.0 {
                            HStack(spacing: 6) {
                                Image(systemName: prediction.isCommuteSufficient ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(prediction.isCommuteSufficient ? .white : .yellow)
                                Text(prediction.commuteSummaryText)
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                Spacer()
                            }
                        }

                        HStack {
                            Text(prediction.confidenceReason)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                            Spacer()
                            if freshness == .expiredCache {
                                Text("缓存超24h，留意静置损耗")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.yellow)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .padding(20)
            }
            .background(ConsumerTheme.heroGradient(for: snap, prefs: prefs))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .shadow(color: ConsumerTheme.accentColor(for: snap, prefs: prefs).opacity(0.24), radius: 14, x: 0, y: 7)
        }
    }

    private func coreElectricalVitalsGrid(snap: BatterySnapshot, prediction: RangePredictionResult) -> some View {
        let avgCellV = snap.totalVoltage / Double(max(1, snap.effectiveCellCount))
        let powerTitle = snap.currentAmps > 0.25 ? "充电功率 / 电流" : (snap.currentAmps < -0.25 ? "放电功率 / 电流" : "实时功率 / 电流")
        let powerSub: String = {
            if abs(snap.currentAmps) <= 0.25 {
                return String(format: "静置待机 (%+.2f A)", snap.currentAmps)
            }
            return String(format: "%+.2f A · 倍率 %.2fC", snap.currentAmps, snap.currentCRate)
        }()
        let outTempStr = ride.outdoorTempC.map { String(format: "%.1f°C", $0) } ?? "--"

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            iconMetricCard(
                icon: "bolt.circle.fill",
                tint: .blue,
                title: "电池总压",
                value: String(format: "%.2f V", snap.totalVoltage),
                subtitle: String(format: "%d串均压 %.3f V (原始)", snap.effectiveCellCount, avgCellV)
            )
            iconMetricCard(
                icon: "gauge.with.dots.needle.67percent",
                tint: snap.currentAmps < -0.25 ? .orange : ConsumerTheme.chargeStart,
                title: powerTitle,
                value: String(format: "%.0f W", snap.powerWatts),
                subtitle: powerSub
            )
            iconMetricCard(
                icon: "battery.75percent",
                tint: ConsumerTheme.emeraldStart,
                title: "剩余能量 / 容量",
                value: String(format: "%.0f Wh", snap.remainingEnergyWh),
                subtitle: String(format: "%.2f / %.0f Ah · 均耗 %.1fWh/km", snap.remainingAh, snap.ratedAh, prediction.basisWhPerKm)
            )
            iconMetricCard(
                icon: "thermometer.medium",
                tint: .orange,
                title: "电芯 / 室外温度",
                value: String(format: "%.1f° / %@", snap.cellTempC, outTempStr),
                subtitle: String(format: "主板 MOS %.1f°C · 温度系数 %.0f%%", snap.mosTempC, prediction.tempFactor * 100.0)
            )
        }
    }

    // =========================================================================
    // MARK: - Tab 1: 健康与充电（分段：电池健康 | 充电账本 | 异常档案）
    // =========================================================================
    private var healthAndChargingTab: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("模块切换", selection: $healthSubTab) {
                    Text("电池健康").tag(0)
                    Text("充电账本 (\(intel.chargingLedger.count))").tag(1)
                    Text("异常档案 (\(intel.anomalyHistory.count))").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                switch healthSubTab {
                case 1:
                    chargingLedgerListView
                case 2:
                    anomalyArchiveListView
                default:
                    batteryHealthScrollView
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("健康与充电管家")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // --- Tab 1.0: 双轨电池健康透视页 ---
    private var batteryHealthScrollView: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                let snap = ble.latestSnapshot
                fourDimensionHealthCard(snap: snap)
                dualTrackCapacityComparisonCard(snap: snap)
                lifepo4CareCard()
                cellDeltaTrendChartCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
    }

    private func fourDimensionHealthCard(snap: BatterySnapshot?) -> some View {
        let restingDelta = intel.healthSamples.first?.restingCellDeltaMV ?? snap?.cellDeltaMV
        let loadDelta = charging.careState.maxRecordedLoadDeltaMV ?? intel.healthSamples.compactMap(\.maxLoadCellDeltaMV).max()
        let uncalDays = charging.careState.daysSinceFullCharge()

        let capStatus: (String, Color) = {
            if let est = intel.latestEstimatedFullCapacityAh(for: snap?.deviceId) {
                let rated = snap?.ratedAh ?? 24.0
                let ratio = est.capacityAh / max(rated, 1.0)
                if ratio >= 0.90 { return ("优良 (≥90%)", ConsumerTheme.emeraldStart) }
                if ratio >= 0.80 { return ("正常衰减", .blue) }
                return ("明显衰减", .orange)
            }
            if let soh = snap?.sohPercent {
                return (soh >= 90 ? "BMS正常" : "建议关注", soh >= 90 ? ConsumerTheme.emeraldStart : .orange)
            }
            return ("待连接评估", .secondary)
        }()

        let restStatus: (String, Color) = {
            guard let d = restingDelta else { return ("待静置采样", .secondary) }
            if d <= 15 { return ("极佳 (\(d)mV)", ConsumerTheme.emeraldStart) }
            if d <= 35 { return ("良好 (\(d)mV)", .blue) }
            return ("偏大 (\(d)mV)", .orange)
        }()

        let loadStatus: (String, Color) = {
            guard let d = loadDelta else { return ("待骑行采样", .secondary) }
            if d <= 80 { return ("稳健 (\(d)mV)", ConsumerTheme.emeraldStart) }
            if d <= 150 { return ("正常 (\(d)mV)", .blue) }
            return ("弱芯预警 (\(d)mV)", .orange)
        }()

        let balanceStatus: (String, Color) = {
            guard let days = uncalDays else { return ("待记录满充", .secondary) }
            if days <= 20 { return ("已校准 (\(days)天前)", ConsumerTheme.emeraldStart) }
            return ("需满充 (\(days)天)", .orange)
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("四维透明健康体检（拒绝伪造黑盒评分）", systemImage: "checkmark.shield.fill")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                Spacer()
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                healthDimensionPill(title: "容量保持状态", status: capStatus.0, color: capStatus.1)
                healthDimensionPill(title: "静置电芯一致性", status: restStatus.0, color: restStatus.1)
                healthDimensionPill(title: "带载放电稳定性", status: loadStatus.0, color: loadStatus.1)
                healthDimensionPill(title: "满充均衡校准", status: balanceStatus.0, color: balanceStatus.1)
            }
        }
        .padding(16)
        .consumerCard()
    }

    private func healthDimensionPill(title: String, status: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(status)
                    .font(.system(.caption, design: .rounded, weight: .bold))
                    .foregroundStyle(color == .secondary ? .secondary : .primary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func dualTrackCapacityComparisonCard(snap: BatterySnapshot?) -> some View {
        let estCapInfo = intel.latestEstimatedFullCapacityAh(for: snap?.deviceId)
        let ratedAh = snap?.ratedAh ?? 24.0

        return VStack(alignment: .leading, spacing: 12) {
            Text("容量与寿命双轨对照（严格区分原始读数与估算值）")
                .font(.system(.subheadline, design: .rounded, weight: .bold))

            HStack(alignment: .top, spacing: 12) {
                // 左列：BMS 原始寄存器读数
                VStack(alignment: .leading, spacing: 8) {
                    Text("BMS 保护板原始值")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.12), in: Capsule())

                    dualTrackRow(label: "报告 SOH", value: snap?.sohPercent.map { String(format: "%.1f%%", $0) } ?? "未读取")
                    dualTrackRow(label: "循环次数", value: snap?.cycleCount.map { "\($0) 次" } ?? "需完整页同步")
                    dualTrackRow(label: "额定容量", value: String(format: "%.1f Ah (%.0fWh)", ratedAh, ratedAh * (snap?.nominalPlatformVoltage ?? 48.0)))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                // 右列：深充放与实测骑行算法估算值
                VStack(alignment: .leading, spacing: 8) {
                    Text("实测算法估算值")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())

                    if let est = estCapInfo {
                        let pct = (est.capacityAh / max(ratedAh, 1.0)) * 100.0
                        dualTrackRow(label: "推算满电容量", value: String(format: "%.1f Ah (%.0f%%)", est.capacityAh, pct))
                        dualTrackRow(label: "有效深充样本", value: "\(est.sampleCount) 次 (跨度≥50%)")
                    } else {
                        dualTrackRow(label: "推算满电容量", value: "待深充采集")
                        Text("单次充电跨度 ≥50% 后自动反推，不编造数值")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    if let whKm = charging.careState.ewmaWhPerKm {
                        dualTrackRow(label: "EWMA 实测电耗", value: String(format: "%.1f Wh/km", whKm))
                    } else {
                        dualTrackRow(label: "EWMA 实测电耗", value: "待带电骑行学习")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(16)
        .consumerCard()
    }

    private func dualTrackRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .rounded, weight: .bold))
                .monospacedDigit()
        }
    }

    private var cellDeltaTrendChartCard: some View {
        let chronological = Array(intel.healthSamples.prefix(30).reversed())
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("电芯压差长期演变趋势")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Spacer()
                Text("已归档 \(intel.healthSamples.count) 天")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if chronological.count >= 2 {
                Chart {
                    ForEach(chronological) { item in
                        if let rest = item.restingCellDeltaMV {
                            LineMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", rest),
                                series: .value("类型", "静置压差")
                            )
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                            PointMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", rest)
                            )
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        if let load = item.maxLoadCellDeltaMV {
                            LineMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", load),
                                series: .value("类型", "带载压差")
                            )
                            .foregroundStyle(.orange)
                            PointMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", load)
                            )
                            .foregroundStyle(.orange)
                        }
                    }
                }
                .frame(height: 170)

                HStack(spacing: 16) {
                    Label("绿线：静置最小压差 (mV)", systemImage: "circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                    Label("橙线：骑行带载最大压差 (mV)", systemImage: "circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("累计 2 天以上连接记录后解锁压差趋势图")
                        .font(.caption.bold())
                    Text("每次连接电池读取完整电芯页时，系统会自动按天归档静置压差与骑行动态压差。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
        }
        .padding(16)
        .consumerCard()
    }

    // --- Tab 1.1: 在线 + 离线双模充电历史账本 ---
    private var chargingLedgerListView: some View {
        let totalKwh = intel.chargingLedger.reduce(0.0) { $0 + ($1.estimatedChargedWh / 1000.0) }
        let estCost = totalKwh * prefs.electricityPricePerKwh

        return List {
            if let session = charging.activeSession {
                Section {
                    chargingCountdownCard(session)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            Section {
                HStack {
                    ledgerSummaryStat(title: "累计记录", value: "\(intel.chargingLedger.count) 次")
                    Divider().frame(height: 28)
                    ledgerSummaryStat(title: "累计补能估算", value: String(format: "%.2f 度", totalKwh))
                    Divider().frame(height: 28)
                    ledgerSummaryStat(title: "估算总电费", value: String(format: "¥%.1f", estCost))
                }
                .padding(16)
                .consumerCard()
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                if intel.chargingLedger.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bolt.batteryblock")
                            .font(.system(size: 40))
                            .foregroundStyle(ConsumerTheme.chargeStart.opacity(0.8))
                        Text("暂无历史充电账本")
                            .font(.subheadline.bold())
                        Text("无论是在车旁插电连蓝牙实时监测，还是全程未开 App 隔夜充电，下次连上电池时系统都会自动识别补能安时并记入账本。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(22)
                    .consumerCard()
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(intel.chargingLedger) { rec in
                        chargingRecordRow(rec)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    .onDelete { idxSet in
                        for i in idxSet {
                            intel.deleteChargingRecord(intel.chargingLedger[i])
                        }
                    }
                }
            } header: {
                HStack {
                    Text("历史补能明细")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if let amp = charging.careState.typicalChargerAmps {
                        Text(String(format: "常用充电器约 %.1fA", amp))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func ledgerSummaryStat(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.headline, design: .rounded, weight: .bold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    private func chargingRecordRow(_ rec: ChargingRecord) -> some View {
        let isLive = (rec.source == .liveBLE)
        let badgeColor: Color = isLive ? ConsumerTheme.chargeStart : .teal
        let kwh = rec.estimatedChargedWh / 1000.0

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(rec.source.label)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.14), in: Capsule())

                if rec.isFullBalanced {
                    Text("满充均衡")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                }

                Spacer()

                Text(rec.endTime.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .lastTextBaseline) {
                Text(String(format: "%.0f%% → %.0f%%", rec.startSOC, rec.endSOC))
                    .font(.system(.title3, design: .rounded, weight: .heavy))
                    .monospacedDigit()

                Spacer()

                Text(String(format: "+%.2f Ah (约 %.2f 度)", rec.chargedAh, kwh))
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(ConsumerTheme.chargeStart)
            }

            HStack {
                Text(String(format: "电压 %.2fV → %.2fV", rec.startVoltage, rec.endVoltage))
                Spacer()
                if let peakW = rec.peakChargingWatts {
                    Text(String(format: "峰值 %.0fW", peakW))
                } else {
                    Text("离车期间完成补能")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .consumerCard()
    }

    // --- Tab 1.2: 五要素电池异常黑匣子档案 ---
    private var anomalyArchiveListView: some View {
        List {
            Section {
                if intel.anomalyHistory.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                        Text("电池运行记录健康，无异常告警")
                            .font(.subheadline.bold())
                        Text("系统会在连接期间实时巡检 BMS 故障寄存器、零下充电、高低温、单串欠压/过压及动态带载压差，一旦触发将在此留存五要素诊断档案。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .consumerCard()
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(intel.anomalyHistory) { event in
                        Button {
                            selectedAnomalyDetail = event
                        } label: {
                            anomalyHistoryCard(event)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            } header: {
                HStack {
                    Text("历史异常诊断黑匣子（点击查看五要素详情）")
                        .font(.system(.caption, design: .rounded, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if intel.anomalyHistory.contains(where: \.isAcknowledged) {
                        Button("清理已读") {
                            intel.clearAcknowledgedAnomalies()
                        }
                        .font(.caption.bold())
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func anomalyHistoryCard(_ event: AnomalyEvent) -> some View {
        let color = ConsumerTheme.severityColor(event.severity)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(event.severity.label)
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(color, in: Capsule())

                if let hex = event.rawFaultHex {
                    Text("0x\(hex)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                }

                Spacer()

                if event.isAcknowledged {
                    Text("已读")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(event.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(event.whatHappened)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .foregroundStyle(.primary)

            Text("异常参数：\(event.triggerParameter)")
                .font(.caption)
                .foregroundStyle(color)

            Text("建议行动：\(event.recommendedAction)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(14)
        .consumerCard()
    }

    // =========================================================================
    // MARK: - Tab 2: 骑行与统计（分段：实时码表 | 行程足迹）
    // =========================================================================
    private var rideAndFootprintsTab: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("骑行视图", selection: $rideSubTab) {
                    Text(ride.isRecording ? "实时码表 (记录中)" : "实时骑行码表").tag(0)
                    Text("行程足迹 (\(ride.rideSummaries.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                if rideSubTab == 0 {
                    ridingCockpitScrollView
                } else {
                    footprintsListView
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("骑行与能耗统计")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("结束本次骑行？", isPresented: $showFinishConfirm, titleVisibility: .visible) {
                Button("保存行程并更新能耗学习") { ride.finishAndSaveRide() }
                Button("放弃本次记录", role: .destructive) { ride.discardRide() }
                Button("继续骑行", role: .cancel) {}
            } message: {
                Text(String(format: "本次已骑行 %.2f km，累计爬升 %.0f m", ride.currentTripKm, ride.tripClimbMeters))
            }
            .alert("校准车辆初始总里程", isPresented: $showOdometerAlert) {
                TextField("输入车辆已有底表公里数 (km)", text: $odometerInput)
                    .keyboardType(.decimalPad)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let normalized = odometerInput.replacingOccurrences(of: ",", with: ".")
                    if let val = Double(normalized) {
                        ride.updateBaseOdometer(val)
                    }
                }
            } message: {
                Text("累计总里程 = 初始底表里程 + App 记录的所有骑行里程。")
            }
        }
    }

    private var ridingCockpitScrollView: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                if ride.forgotStopSuggested {
                    forgotStopBanner
                }
                cockpitGaugeCard
                cockpitActionConsole
                sportMetricsGrid
                cockpitMapPreviewCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
    }

    private var forgotStopBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.badge.exclamationmark.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到已离开爱车并长时间静止")
                    .font(.system(.caption, design: .rounded, weight: .bold))
                Text("点击保存时将自动裁剪末尾静止等待时间，不影响均速。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("立即保存") {
                ride.finishAndSaveRide()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        }
        .padding(12)
        .consumerCard()
    }

    private var cockpitGaugeCard: some View {
        let speedRatio = min(max(ride.currentSpeedKmh / 45.0, 0), 1.0)
        let accent = ConsumerTheme.accentColor(for: ble.latestSnapshot, prefs: prefs)

        let badgeLabel: String = {
            if ride.isPaused { return "手动已暂停" }
            if ride.isAutoPaused { return "等灯自动暂停" }
            return "行程记录中"
        }()
        let badgeColor: Color = (ride.isPaused || ride.isAutoPaused) ? .orange : .green

        return VStack(spacing: 14) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(ride.gpsStatusText.contains("良好") ? ConsumerTheme.emeraldStart : .orange)
                    Text(ride.gpsStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.04), in: Capsule())

                Spacer()

                if ride.isRecording {
                    HStack(spacing: 5) {
                        Circle().fill(badgeColor).frame(width: 6, height: 6)
                        Text(badgeLabel)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(badgeColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(badgeColor.opacity(0.14), in: Capsule())
                }
            }

            ZStack {
                Circle()
                    .trim(from: 0, to: 0.667)
                    .stroke(Color.primary.opacity(0.07), style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(150))

                Circle()
                    .trim(from: 0, to: 0.667 * max(speedRatio, ride.isRecording ? 0.015 : 0.0))
                    .stroke(
                        AngularGradient(
                            colors: [ConsumerTheme.emeraldStart, .cyan, .blue, .orange],
                            center: .center,
                            startAngle: .degrees(140),
                            endAngle: .degrees(395)
                        ),
                        style: StrokeStyle(lineWidth: 16, lineCap: .round)
                    )
                    .rotationEffect(.degrees(150))
                    .animation(.spring(response: 0.42, dampingFraction: 0.82), value: ride.currentSpeedKmh)

                VStack(spacing: 2) {
                    Text(String(format: "%.1f", ride.currentSpeedKmh))
                        .font(.system(size: 62, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("km/h")
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .offset(y: -8)

                VStack {
                    Spacer()
                    if let snap = ble.latestSnapshot {
                        let soc = snap.socExact ?? 0
                        let pred = RangePredictionEngine.predict(snapshot: snap, prefs: prefs, care: charging.careState)
                        HStack(spacing: 8) {
                            Image(systemName: snap.currentAmps > 0.25 ? "bolt.fill" : "bolt.batteryblock.fill")
                                .font(.caption)
                                .foregroundStyle(accent)
                            Text(String(format: "%.0f%%", soc))
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                            Text("约 \(pred.expectedKm) km (\(pred.conservativeKm)~\(pred.ecoKm))")
                                .font(.system(.caption, design: .rounded, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.045), in: Capsule())
                    } else {
                        Button {
                            showScannerSheet = true
                        } label: {
                            Text("点击搜索并绑定爱车电池")
                                .font(.caption2.bold())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: 226, height: 214)

            Divider().opacity(0.6)

            HStack(spacing: 0) {
                cockpitBottomStat(title: "本次里程", value: String(format: "%.2f", ride.currentTripKm), unit: "km")
                Divider().frame(height: 28)
                cockpitBottomStat(title: "有效时长", value: Self.formatDuration(ride.elapsedSeconds), unit: "")
                Divider().frame(height: 28)
                cockpitBottomStat(title: "累计总里程", value: String(format: "%.1f", ride.totalOdometerKm), unit: "km")
            }
        }
        .padding(18)
        .consumerCard()
    }

    private func cockpitBottomStat(title: String, value: String, unit: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var cockpitActionConsole: some View {
        HStack(spacing: 12) {
            if !ride.isRecording {
                Button {
                    ride.startRide()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.subheadline.bold())
                        Text("开始骑行记录")
                            .font(.system(.headline, design: .rounded, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        LinearGradient(colors: [ConsumerTheme.emeraldStart, ConsumerTheme.emeraldEnd], startPoint: .leading, endPoint: .trailing),
                        in: Capsule()
                    )
                    .shadow(color: ConsumerTheme.emeraldStart.opacity(0.32), radius: 10, x: 0, y: 5)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    ride.isPaused ? ride.resumeRide() : ride.pauseRide()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ride.isPaused ? "play.fill" : "pause.fill")
                        Text(ride.isPaused ? "继续骑行" : "暂停")
                    }
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        LinearGradient(colors: [.orange, Color(red: 0.92, green: 0.45, blue: 0.12)], startPoint: .leading, endPoint: .trailing),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Button {
                    showFinishConfirm = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                        Text("结束保存")
                    }
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        LinearGradient(colors: [Color(red: 0.95, green: 0.30, blue: 0.28), Color(red: 0.80, green: 0.18, blue: 0.22)], startPoint: .leading, endPoint: .trailing),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                ride.keepScreenOn.toggle()
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: ride.keepScreenOn ? "sun.max.fill" : "sun.max")
                        .font(.system(size: 16, weight: .semibold))
                    Text("常亮")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(ride.keepScreenOn ? .orange : .secondary)
                .frame(width: 52, height: 52)
                .background(
                    ride.keepScreenOn ? Color.orange.opacity(0.15) : Color(.secondarySystemGroupedBackground),
                    in: Circle()
                )
                .overlay(
                    Circle().stroke(ride.keepScreenOn ? Color.orange.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var sportMetricsGrid: some View {
        let powerText: String = {
            if ride.isRecording && ride.tripPeakPowerWatts > 0 {
                return String(format: "峰值 %.0f W", ride.tripPeakPowerWatts)
            }
            return ble.latestSnapshot.map { String(format: "实时 %.0f W", $0.powerWatts) } ?? "未连接 BMS"
        }()
        let cellTempText = ble.latestSnapshot.map { String(format: "%.1f°C", $0.cellTempC) } ?? "--"
        let outTempText = ride.outdoorTempC.map { String(format: "%.1f°C", $0) } ?? "--"

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            iconMetricCard(
                icon: "speedometer",
                tint: .indigo,
                title: "平均 / 最高时速",
                value: String(format: "%.1f / %.1f", ride.tripAvgSpeedKmh, ride.tripMaxSpeedKmh),
                subtitle: prefs.autoPauseEnabled ? "支持等灯自动暂停" : "单位 km/h"
            )
            iconMetricCard(
                icon: "mountain.2.fill",
                tint: .teal,
                title: "本次爬升 / 海拔",
                value: String(format: "+%.0f m", ride.tripClimbMeters),
                subtitle: "当前海拔 \(ride.currentAltitudeMeters.map { String(format: "%.0f m", $0) } ?? "--")"
            )
            iconMetricCard(
                icon: "thermometer.medium",
                tint: .orange,
                title: "室外 / 电池温度",
                value: "\(outTempText) / \(cellTempText)",
                subtitle: powerText
            )
            iconMetricCard(
                icon: "trophy.fill",
                tint: .yellow,
                title: "历史最高时速",
                value: String(format: "%.1f km/h", ride.liveBestMaxSpeedKmh),
                subtitle: String(format: "累计总爬升 %.0f m", ride.liveTotalClimbMeters)
            )
        }
    }

    private var cockpitMapPreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("实时路线地图（国内道路纠偏）", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Spacer()
                if !ride.activeTrackPoints.isEmpty {
                    Text("\(ride.activeTrackPoints.count) 点")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button {
                    showFullScreenMap = true
                } label: {
                    HStack(spacing: 4) {
                        Text("全屏")
                            .font(.system(size: 11, weight: .semibold))
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Map(position: $mapCamera) {
                UserAnnotation()
                if ride.activeTrackPoints.count >= 2 {
                    MapPolyline(coordinates: ride.activeTrackPoints.map(\.mapCoordinate))
                        .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                }
                if let first = ride.activeTrackPoints.first {
                    Marker("出发点", coordinate: first.mapCoordinate)
                        .tint(.green)
                }
            }
            .frame(height: 195)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(14)
        .consumerCard()
    }

    private var footprintsListView: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(prefs.vehicleNickname) · 累计总里程")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.8))
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(String(format: "%.1f", ride.totalOdometerKm))
                                    .font(.system(size: 38, weight: .heavy, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                Text("km")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                        Spacer()
                        Button {
                            odometerInput = String(format: "%.1f", ride.lifetimeStats.baseOdometerKm)
                            showOdometerAlert = true
                        } label: {
                            Text("校准总里程")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.20), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    HStack {
                        achievementPill("历史极速", String(format: "%.1f km/h", ride.liveBestMaxSpeedKmh))
                        Spacer()
                        achievementPill("累计爬升", String(format: "%.0f m", ride.liveTotalClimbMeters))
                        Spacer()
                        achievementPill("出行次数", "\(ride.lifetimeStats.rideCount) 次")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(18)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.14, green: 0.20, blue: 0.30), Color(red: 0.08, green: 0.42, blue: 0.42)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                if ride.rideSummaries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bicycle.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(ConsumerTheme.emeraldStart.opacity(0.8))
                        Text("还没有骑行足迹")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        Text("连着电池骑行并保存行程后，不仅能回放路线与功率曲线，还会自动训练 EWMA 智能续航模型。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .consumerCard()
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(ride.rideSummaries) { summary in
                        ZStack {
                            NavigationLink {
                                RideTrackDetailView(summary: summary)
                            } label: {
                                EmptyView()
                            }
                            .opacity(0)

                            rideHistoryCard(summary)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                    .onDelete { indexSet in
                        for idx in indexSet {
                            ride.deleteRideSummary(ride.rideSummaries[idx])
                        }
                    }
                }
            } header: {
                HStack {
                    Text("全部行程记录（\(ride.rideSummaries.count)）")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if !ride.rideSummaries.isEmpty {
                        Text("左滑可删除")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    // =========================================================================
    // MARK: - Tab 3: 管家工具（设备绑定、通勤/续航/电价配置、备份恢复与验收沙盒）
    // =========================================================================
    private var stewardToolsTab: some View {
        StewardToolsFormView(prefs: $prefs, onOpenScanner: {
            showScannerSheet = true
        })
    }

    // =========================================================================
    // MARK: - 跨页复用组件（充电倒计时、满充养护、15 串均衡谱、通用磁贴）
    // =========================================================================
    private func chargingCountdownCard(_ session: ActiveChargingSession) -> some View {
        TimelineView(.periodic(from: .now, by: 15.0)) { context in
            let now = context.date
            let projSOC = session.projectedSOC(at: now)
            let leftMin = session.remainingMinutes(at: now)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.badge.clock.fill")
                            .foregroundStyle(ConsumerTheme.chargeStart)
                        Text("智能充电倒计时")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                    }
                    Spacer()
                    Text(session.isLiveBLE ? "蓝牙直连监控" : "离车离线推算中")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(session.isLiveBLE ? ConsumerTheme.chargeStart : .orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((session.isLiveBLE ? ConsumerTheme.chargeStart : Color.orange).opacity(0.14), in: Capsule())
                }

                HStack(alignment: .lastTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("预计充满时刻")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(session.estimatedFullDate.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 28, weight: .heavy, design: .rounded))
                            .foregroundStyle(ConsumerTheme.chargeStart)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(leftMin > 0 ? "约剩 \(leftMin) 分钟" : "预计已完成满充均衡")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        Text(String(format: "推算电量 %.0f%% · %.0fW (%.1fA)", projSOC, session.chargingWatts, session.chargingAmps))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                ProgressView(value: min(max(projSOC, 0), 100), total: 100)
                    .tint(ConsumerTheme.chargeStart)

                HStack {
                    Text(charging.isLiveActivityRunning ? "灵动岛与充满提醒已激活" : "锁屏充满定时推送已就绪")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("结束倒计时") {
                        charging.stopChargingSessionManually()
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(.red)
                }
            }
            .padding(16)
            .consumerCard()
        }
    }

    private func lifepo4CareCard() -> some View {
        let days = charging.careState.daysSinceFullCharge()
        let needBalance = (days ?? 0) >= 20
        let statusTitle: String = {
            if let d = days {
                return d == 0 ? "今日已完成满充均衡校准" : "距上次满充均衡 \(d) 天"
            }
            return "尚未记录过满充校准日期"
        }()
        let subHint: String = {
            if needBalance {
                return "磷酸铁锂长期浅充易产生库仑计漂移（导致续航置信度下降），建议近期充满至跳灯一次以触发被动均衡。"
            }
            let loadText = charging.careState.maxRecordedLoadDeltaMV.map { "历史最大带载压差 \($0) mV" } ?? "骑行时保持蓝牙连接可捕捉动态带载压差"
            return "建议每 20 天左右满充一次校准 SOC · \(loadText)"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(statusTitle, systemImage: needBalance ? "battery.75percent" : "leaf.circle.fill")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(needBalance ? .orange : ConsumerTheme.emeraldStart)
                Spacer()
                Button("标记今日已满充") {
                    charging.markFullChargedToday()
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ConsumerTheme.emeraldStart)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                .buttonStyle(.plain)
            }
            Text(subHint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .consumerCard()
    }

    private func cellEqualizerCard(_ snap: BatterySnapshot) -> some View {
        let validCells = snap.cellVoltages?.compactMap { $0 } ?? []
        let count = snap.effectiveCellCount

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("电芯一致性透视（\(count) 串磷酸铁锂）")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                    if let minV = snap.minCellVoltage, let maxV = snap.maxCellVoltage {
                        Text(String(format: "最低 %.3fV ~ 最高 %.3fV · 压差 %d mV", minV, maxV, snap.cellDeltaMV ?? 0))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !validCells.isEmpty {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                            showAllCellsDetail.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showAllCellsDetail ? "收起毫伏" : "15串明细")
                                .font(.system(size: 11, weight: .semibold))
                            Image(systemName: showAllCellsDetail ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if !validCells.isEmpty {
                let minV = validCells.min() ?? 3.20
                let maxV = validCells.max() ?? 3.35
                let minBase = minV - 0.015
                let span = max(maxV - minBase, 0.03)

                HStack(alignment: .bottom, spacing: 5) {
                    ForEach(Array(validCells.enumerated()), id: \.offset) { idx, v in
                        let ratio = min(max((v - minBase) / span, 0.28), 1.0)
                        let isWeakMin = (maxV - minV >= 0.030) && abs(v - minV) < 0.0005
                        let isPeakMax = (maxV - minV >= 0.005) && abs(v - maxV) < 0.0005
                        let barColors: [Color] = isWeakMin
                            ? [.orange, .red]
                            : (isPeakMax ? [.cyan, ConsumerTheme.emeraldStart] : [ConsumerTheme.emeraldStart, ConsumerTheme.emeraldEnd])

                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(LinearGradient(colors: barColors, startPoint: .top, endPoint: .bottom))
                                .frame(height: 46 * ratio)
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: isWeakMin ? .heavy : .medium, design: .rounded))
                                .foregroundStyle(isWeakMin ? .red : .secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .bottom)
                    }
                }
                .frame(height: 64, alignment: .bottom)
                .padding(.horizontal, 6)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if showAllCellsDetail, let cells = snap.cellVoltages {
                    Divider()
                    VStack(spacing: 8) {
                        ForEach(Array(cells.enumerated()), id: \.offset) { idx, voltage in
                            let isUnder = (voltage ?? 3.2) < 2.85
                            HStack(spacing: 10) {
                                Text(String(format: "第 %02d 串", idx + 1))
                                    .font(.system(size: 12, weight: .medium, design: .rounded))
                                    .foregroundStyle(isUnder ? .red : .secondary)
                                    .frame(width: 54, alignment: .leading)

                                GeometryReader { geo in
                                    let v = voltage ?? 0
                                    let ratio = min(max((v - 2.75) / (3.65 - 2.75), 0.06), 1.0)
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.07))
                                        Capsule()
                                            .fill(isUnder ? Color.red : ConsumerTheme.emeraldStart.opacity(0.85))
                                            .frame(width: geo.size.width * ratio)
                                    }
                                }
                                .frame(height: 8)

                                Text(voltage.map { String(format: "%.3f V", $0) } ?? "--")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isUnder ? .red : .primary)
                                    .frame(width: 58, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("靠近电动车完成一次 124B 完整同步后，将在此展示各串电芯一致性柱状图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .consumerCard()
    }

    private var friendlyEmptyBatteryCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(ConsumerTheme.emeraldStart)
            Text("欢迎使用智能电池管家")
                .font(.system(.title3, design: .rounded, weight: .bold))
            Text("请先在微信后台彻底划掉可能抢占单路蓝牙的原厂小程序，走到电动车 1~2 米内点击下方按钮搜索并绑定您的电池。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            Button {
                showScannerSheet = true
            } label: {
                Label("搜索并绑定蓝牙电池", systemImage: "magnifyingglass")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsumerTheme.emeraldStart)
        }
        .frame(maxWidth: .infinity)
        .padding(26)
        .consumerCard()
    }

    private func achievementPill(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
            Text(value)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }

    private func rideHistoryCard(_ rec: RideSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(ConsumerTheme.emeraldStart.opacity(0.14))
                            .frame(width: 34, height: 34)
                        Image(systemName: "bicycle")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rec.startTime.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        Text("有效用时 \(Self.formatDuration(rec.elapsedSeconds))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(String(format: "%.2f", rec.distanceKm))
                        .font(.system(.title3, design: .rounded, weight: .heavy))
                        .monospacedDigit()
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                    Text("km")
                        .font(.caption.bold())
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                }
            }

            Divider().opacity(0.5)

            HStack {
                historyMiniTag(icon: "speedometer", text: String(format: "均速 %.1f", rec.avgSpeedKmh))
                Spacer()
                historyMiniTag(icon: "flame.fill", text: String(format: "极速 %.1f", rec.maxSpeedKmh))
                Spacer()
                historyMiniTag(icon: "mountain.2.fill", text: String(format: "+%.0f m", rec.climbMeters))
                if let ah = rec.consumedAh {
                    Spacer()
                    historyMiniTag(icon: "bolt.fill", text: String(format: "-%.2f Ah", ah))
                } else if let peakW = rec.peakPowerWatts {
                    Spacer()
                    historyMiniTag(icon: "bolt.fill", text: String(format: "%.0f W", peakW))
                }
            }
        }
        .padding(14)
        .consumerCard()
    }

    private func historyMiniTag(icon: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private func iconMetricCard(icon: String, tint: Color, title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint.opacity(0.14))
                        .frame(width: 30, height: 30)
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(value)
                .font(.system(.headline, design: .rounded, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .consumerCard()
    }

    static func formatDuration(_ totalSeconds: Int) -> String {
        let h = totalSeconds / 3600
        let m = (totalSeconds % 3600) / 60
        let s = totalSeconds % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 五要素结构化异常诊断详情弹窗
struct AnomalyDetailSheet: View {
    let event: AnomalyEvent
    var onAcknowledge: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let color = ConsumerTheme.severityColor(event.severity)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 10) {
                        Text(event.severity.label)
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(color, in: Capsule())
                        Text(event.timestamp.formatted(date: .numeric, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    diagnosticSection(index: "1", title: "发生了什么", content: event.whatHappened, highlight: color)
                    diagnosticSection(index: "2", title: "异常参数与原始读数", content: event.triggerParameter + (event.rawFaultHex.map { "\nBMS 故障寄存器 (bytes 4..11): 0x\($0)" } ?? ""), highlight: .primary)
                    diagnosticSection(index: "3", title: "异常程度评估", content: event.severityDescription, highlight: .primary)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("4. 可能的原因")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        ForEach(event.possibleCauses, id: \.self) { cause in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•").bold().foregroundStyle(color)
                                Text(cause)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .consumerCard()

                    diagnosticSection(index: "5", title: "安全行动建议（只读监测，不修改保护板）", content: event.recommendedAction, highlight: ConsumerTheme.emeraldStart)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("事发时电学现场快照")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Text(event.snapshotSummary)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button {
                        onAcknowledge()
                        dismiss()
                    } label: {
                        Text("我已知晓（标记为已读）")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(ConsumerTheme.emeraldStart, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("电池异常诊断详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func diagnosticSection(index: String, title: String, content: String, highlight: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(index). \(title)")
                .font(.system(.subheadline, design: .rounded, weight: .bold))
            Text(content)
                .font(.subheadline)
                .foregroundStyle(highlight == .primary ? .secondary : highlight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .consumerCard()
    }
}

// MARK: - Tab 3 管家工具完整设置页（实时自动保存偏好 + 备份自检 + 5 场景验收沙盒）
struct StewardToolsFormView: View {
    @Binding var prefs: VehiclePreferences
    var onOpenScanner: () -> Void

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared

    @State private var qweatherHostInput: String = ""
    @State private var qweatherKeyInput: String = ""
    @State private var weatherSavedHint: String? = nil
    @State private var backupExportURL: URL?
    @State private var showBackupImporter = false
    @State private var importFeedbackMessage: String?
    @State private var showSandboxExpanded = false

    var body: some View {
        NavigationStack {
            Form {
                Section("爱车与蓝牙设备管理") {
                    HStack {
                        Text("爱车昵称")
                        Spacer()
                        TextField("例如：我的小迪", text: $prefs.vehicleNickname)
                            .multilineTextAlignment(.trailing)
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("绑定电池设备")
                            Text(ble.connectionStatusText + (ble.latestSnapshot?.batterySN.map { " · SN:\($0)" } ?? ""))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("搜索 / 切换") {
                            onOpenScanner()
                        }
                        .font(.caption.bold())
                        .buttonStyle(.borderedProminent)
                        .tint(ConsumerTheme.emeraldStart)
                    }

                    if ble.isConnected || ble.boundDeviceUUIDString != nil {
                        HStack(spacing: 12) {
                            if ble.isConnected {
                                Button("断开当前蓝牙", role: .destructive) {
                                    ble.disconnect()
                                }
                                .font(.caption)
                            }
                            Spacer()
                            if ble.boundDeviceUUIDString != nil {
                                Button("解除设备绑定记忆") {
                                    ble.unbindCurrentBattery()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Toggle("启用 EWMA 实测能耗自学习", isOn: $prefs.useAutoLearnedRange)

                    if let whKm = charging.careState.ewmaWhPerKm,
                       let learnedKm = charging.careState.learnedFullRangeKm(ratedAh: ble.latestSnapshot?.ratedAh ?? 24.0) {
                        HStack {
                            Text(String(format: "近期实测 %.1f Wh/km（累计 %.1f km）", whKm, charging.careState.learnedSampleKm))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("折合满电约 \(learnedKm) km")
                                .font(.caption.bold())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("预设满电基准续航")
                            Spacer()
                            Text("\(Int(prefs.fullChargeRangeKm)) km")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        Slider(value: $prefs.fullChargeRangeKm, in: 30...130, step: 1)
                            .tint(ConsumerTheme.emeraldStart)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("日常通勤往返总距离")
                            Spacer()
                            Text(prefs.dailyCommuteRoundTripKm < 1 ? "未开启" : "\(Int(prefs.dailyCommuteRoundTripKm)) km")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundStyle(.blue)
                        }
                        Slider(value: $prefs.dailyCommuteRoundTripKm, in: 0...80, step: 1)
                            .tint(.blue)
                    }

                    Toggle("冬季铁锂低温连续折算", isOn: $prefs.winterTempCompensation)
                } header: {
                    Text("智能续航与通勤往返评估")
                } footer: {
                    Text("设置日常通勤往返距离后，首页会自动评估当前余电跑完往返后的预计剩余电量。")
                }

                Section("骑行启停、充电参数与电价") {
                    Toggle("红绿灯路口 8 秒自动暂停", isOn: $prefs.autoPauseEnabled)
                    Toggle("离车 10 分钟忘关提醒与裁尾", isOn: $prefs.forgotStopReminderEnabled)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("铁锂充电末端均衡预留")
                            Spacer()
                            Text("\(Int(prefs.chargingTailMinutes)) 分钟")
                                .font(.subheadline.bold())
                                .foregroundStyle(ConsumerTheme.chargeStart)
                        }
                        Slider(value: $prefs.chargingTailMinutes, in: 10...50, step: 5)
                            .tint(ConsumerTheme.chargeStart)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("低电量提醒变色线")
                            Spacer()
                            Text("\(Int(prefs.lowBatteryWarningPercent))%")
                                .font(.subheadline.bold())
                                .foregroundStyle(.orange)
                        }
                        Slider(value: $prefs.lowBatteryWarningPercent, in: 10...35, step: 5)
                            .tint(.orange)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("充电电费单价")
                            Spacer()
                            Text(String(format: "¥%.2f / 度", prefs.electricityPricePerKwh))
                                .font(.subheadline.bold().monospacedDigit())
                        }
                        Slider(value: $prefs.electricityPricePerKwh, in: 0.30...2.00, step: 0.05)
                    }
                }

                Section {
                    if let url = backupExportURL {
                        ShareLink(item: url) {
                            Label("分享并保存 V1.5 全量备份包 (.json)", systemImage: "square.and.arrow.up.fill")
                                .fontWeight(.semibold)
                        }
                    } else {
                        Button {
                            backupExportURL = ride.exportFullBackupFile()
                        } label: {
                            Label("生成全量备份包（含行程/充电账本/健康/异常）", systemImage: "externaldrive.badge.plus")
                        }
                    }

                    Button {
                        showBackupImporter = true
                    } label: {
                        Label("从备份文件恢复历史数据", systemImage: "arrow.down.doc.fill")
                    }

                    if let msg = importFeedbackMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                } header: {
                    Text("数据防丢整包备份（兼容旧版备份导入）")
                }

                Section {
                    TextField("和风 API Host（留空默认用免密钥 Open-Meteo）", text: $qweatherHostInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    SecureField("和风 API Key（仅存本机沙盒，不进 Git）", text: $qweatherKeyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    Button("保存气象凭据并立即测试刷新") {
                        QWeatherConfig.saveOverride(host: qweatherHostInput, key: qweatherKeyInput)
                        ride.requestLocationAndRefreshWeather()
                        weatherSavedHint = "已保存并触发刷新"
                    }
                    .font(.caption.bold())

                    if let note = ride.lastWeatherFallbackNote {
                        Text(note).font(.caption2).foregroundStyle(.orange)
                    } else if let saved = weatherSavedHint {
                        Text(saved).font(.caption2).foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                } header: {
                    Text("高可用室外气象源（异常自动降级）")
                }

                Section("系统通道状态自检") {
                    HStack {
                        Text("当前生效气象数据源").font(.caption)
                        Spacer()
                        Text(ride.activeWeatherSource)
                            .font(.caption.bold())
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                    diagRow(
                        title: "App Groups 跨进程共享容器",
                        ok: SharedSnapshotStore.isAppGroupActive,
                        okText: "已挂载",
                        warnText: "个人证书已降级沙盒"
                    )
                    diagRow(
                        title: "灵动岛 / 锁屏实时活动配置",
                        ok: charging.isLiveActivityPlistEnabled,
                        okText: "已启用",
                        warnText: "需开启 Supports Live Activities"
                    )
                    HStack {
                        Text("充满与异常本地推送通知").font(.caption)
                        Spacer()
                        if charging.notificationAuthorized {
                            Text("已授权").font(.caption.bold()).foregroundStyle(ConsumerTheme.emeraldStart)
                        } else {
                            Button("点击开启授权") {
                                charging.requestNotificationPermission()
                            }
                            .font(.caption.bold())
                        }
                    }
                }

                Section {
                    DisclosureGroup("功能验收模拟沙盒（室内一键测试极端工况）", isExpanded: $showSandboxExpanded) {
                        ForEach(DebugSampleScenario.allCases) { scenario in
                            Button {
                                ble.injectDebugScenario(scenario)
                            } label: {
                                Label(scenario.rawValue, systemImage: "sparkles")
                                    .font(.caption)
                            }
                        }
                        Text("提示：注入样本仅用于验收异常诊断、低温续航折算与离线充电跳变识别；靠近实车重连蓝牙后即自动覆盖回真实 BMS 数据。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.bold())
                }
            }
            .navigationTitle("管家工具与设置")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        let added = try ride.importFullBackup(from: url)
                        prefs = VehiclePreferencesStore.load()
                        importFeedbackMessage = "恢复成功！新增合并 \(added) 条行程及相关账本档案。"
                    } catch {
                        importFeedbackMessage = "备份解析失败：\(error.localizedDescription)"
                    }
                case .failure(let err):
                    importFeedbackMessage = "取消或读取失败：\(err.localizedDescription)"
                }
            }
            .onAppear {
                qweatherHostInput = QWeatherConfig.effectiveHost
                qweatherKeyInput = QWeatherConfig.effectiveKey
            }
        }
    }

    private func diagRow(title: String, ok: Bool, okText: String, warnText: String) -> some View {
        HStack {
            Text(title).font(.caption)
            Spacer()
            HStack(spacing: 4) {
                Circle()
                    .fill(ok ? ConsumerTheme.emeraldStart : Color.orange)
                    .frame(width: 7, height: 7)
                Text(ok ? okText : warnText)
                    .font(.caption.bold())
                    .foregroundStyle(ok ? ConsumerTheme.emeraldStart : .orange)
            }
        }
    }
}

// MARK: - 可搜索多车型蓝牙设备选择面板
struct BatteryScannerSheet: View {
    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @State private var searchText: String = ""
    @State private var filterRecommendedOnly: Bool = true
    @Environment(\.dismiss) private var dismiss

    private var filteredDevices: [DiscoveredBLEBattery] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ble.discoveredDevices.filter { item in
            let isBound = (item.id.uuidString == ble.boundDeviceUUIDString)
            if filterRecommendedOnly && !item.isLikelyCompatibleBMS && !isBound {
                return false
            }
            guard !keyword.isEmpty else { return true }
            return item.name.lowercased().contains(keyword)
                || (item.batterySN?.lowercased().contains(keyword) ?? false)
                || item.shortUUID.lowercased().contains(keyword)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("设备筛选", selection: $filterRecommendedOnly) {
                        Text("推荐 BMS 电池").tag(true)
                        Text("附近全部蓝牙 (\(ble.discoveredDevices.count))").tag(false)
                    }
                    .pickerStyle(.segmented)

                    if let compatErr = ble.lastCompatibilityError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(compatErr)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        HStack(spacing: 8) {
                            if ble.isScanningList {
                                ProgressView().controlSize(.small)
                            } else {
                                Circle()
                                    .fill(ble.isConnected ? Color.green : Color.secondary)
                                    .frame(width: 8, height: 8)
                            }
                            Text(ble.isScanningList ? "正在搜索附近蓝牙广播，请靠近电池 1~2 米..." : ble.connectionStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    if filteredDevices.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text(ble.isScanningList ? "正在检索附近的电池信号..." : "未找到匹配的蓝牙设备")
                                .font(.subheadline.bold())
                            Text("请确认微信后台已彻底关闭占用蓝牙的电池小程序。若您的车型使用自定义名称，可切换查看全部蓝牙设备。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            if filterRecommendedOnly && !ble.discoveredDevices.isEmpty {
                                Button("查看附近全部 \(ble.discoveredDevices.count) 个蓝牙设备") {
                                    filterRecommendedOnly = false
                                }
                                .font(.caption.bold())
                                .buttonStyle(.borderedProminent)
                                .tint(ConsumerTheme.emeraldStart)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    } else {
                        ForEach(filteredDevices) { item in
                            Button {
                                ble.selectAndConnect(item)
                            } label: {
                                deviceRow(item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text(filterRecommendedOnly ? "识别到的疑似锂电 BMS 设备" : "周围全部可连接蓝牙外设")
                } footer: {
                    Text("支持搭载 Nordic UART (6E400001) 与 F403 串口协议的两轮车锂电池。点击任意设备将自动校验服务兼容性。")
                }
            }
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索蓝牙名称、电池SN尾号或UUID"
            )
            .navigationTitle("搜索并选择电池")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        ble.stopInteractiveDeviceScan()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ble.isScanningList ? "停止" : "重新扫描") {
                        if ble.isScanningList {
                            ble.stopInteractiveDeviceScan()
                        } else {
                            ble.startInteractiveDeviceScan()
                        }
                    }
                }
            }
            .onAppear { ble.startInteractiveDeviceScan() }
            .onDisappear { ble.stopInteractiveDeviceScan() }
            .onChange(of: ble.latestSnapshot?.timestamp) { _, newValue in
                if newValue != nil && ble.isConnected {
                    dismiss()
                }
            }
        }
    }

    private func deviceRow(_ item: DiscoveredBLEBattery) -> some View {
        let isBound = (item.id.uuidString == ble.boundDeviceUUIDString)
        let signalColor: Color = item.rssi >= -68 ? ConsumerTheme.emeraldStart : (item.rssi >= -82 ? .orange : .secondary)

        return HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(signalColor)
                Text("\(item.rssi)dBm")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 48)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)

                    if isBound {
                        Text(ble.isConnected ? "当前已连接" : "已绑定")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ConsumerTheme.chargeStart, in: Capsule())
                    } else if item.isLikelyCompatibleBMS {
                        Text("推荐 BMS")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                    }
                }

                if let sn = item.batterySN {
                    Text("SN: \(sn)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("识别码: \(item.shortUUID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: isBound && ble.isConnected ? "checkmark.circle.fill" : "chevron.right")
                .font(.subheadline)
                .foregroundStyle(isBound && ble.isConnected ? ConsumerTheme.emeraldStart : .secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 全屏骑行地图模态页
struct FullScreenRideMapView: View {
    @ObservedObject var ride: RidingManager
    let snapshot: BatterySnapshot?
    let prefs: VehiclePreferences
    @Binding var mapCamera: MapCameraPosition
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $mapCamera) {
                UserAnnotation()
                if ride.activeTrackPoints.count >= 2 {
                    MapPolyline(coordinates: ride.activeTrackPoints.map(\.mapCoordinate))
                        .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                }
                if let first = ride.activeTrackPoints.first {
                    Marker("出发点", coordinate: first.mapCoordinate)
                        .tint(.green)
                }
            }
            .ignoresSafeArea()

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "%.1f km/h", ride.currentSpeedKmh))
                        .font(.system(.title2, design: .rounded, weight: .heavy))
                        .monospacedDigit()
                    Text(String(format: "本次 %.2f km · 爬升 +%.0f m", ride.currentTripKm, ride.tripClimbMeters))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let snap = snapshot {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.0f%%", snap.socExact ?? 0))
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                        Text("约 \(snap.smartEstimatedRangeKm(prefs: prefs)) km")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
    }
}

// MARK: - 历史单次轨迹地图回放、机电曲线与 GPX 导出详情页
struct RideTrackDetailView: View {
    let summary: RideSummary

    @State private var points: [TrackPoint] = []
    @State private var detailCamera: MapCameraPosition = .automatic
    @State private var gpxExportURL: URL?
    @State private var selectedChartTab: Int = 0

    private var hasBMSPowerCurve: Bool {
        points.contains { ($0.powerWatts ?? 0) > 0 }
    }

    private var sampledChartPoints: [TrackPoint] {
        guard points.count > 120 else { return points }
        let step = max(1, points.count / 120)
        return stride(from: 0, to: points.count, by: step).map { points[$0] }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                Map(position: $detailCamera) {
                    if points.count >= 2 {
                        MapPolyline(coordinates: points.map(\.mapCoordinate))
                            .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                    }
                    if let first = points.first {
                        Marker("起点", coordinate: first.mapCoordinate)
                            .tint(.green)
                    }
                    if let last = points.last, points.count >= 2 {
                        Marker("终点", coordinate: last.mapCoordinate)
                            .tint(.red)
                    }
                }
                .frame(height: 275)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(0.05), lineWidth: 0.8)
                )

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("行程总距离")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(String(format: "%.2f", summary.distanceKm))
                                .font(.system(size: 34, weight: .heavy, design: .rounded))
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                            Text("km")
                                .font(.headline)
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                    }
                    Spacer()
                    if let s0 = summary.startSOC, let s1 = summary.endSOC {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("电池电量变化")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(String(format: "%.0f%% → %.0f%%", s0, s1))
                                .font(.system(.title3, design: .rounded, weight: .bold))
                        }
                    }
                }
                .padding(18)
                .consumerCard()

                if sampledChartPoints.count >= 3 {
                    telemetryChartCard
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    detailTile("有效时长 / 移动时长", "\(ContentView.formatDuration(summary.elapsedSeconds)) / \(ContentView.formatDuration(summary.movingSeconds))")
                    detailTile("平均 / 最高时速", String(format: "%.1f / %.1f km/h", summary.avgSpeedKmh, summary.maxSpeedKmh))
                    detailTile("累计爬升", String(format: "+%.0f m", summary.climbMeters))
                    detailTile("当时室外温度", summary.outdoorTempC.map { String(format: "%.1f °C", $0) } ?? "--")
                    if let ah = summary.consumedAh {
                        detailTile("本次消耗容量", String(format: "%.2f Ah (约 %.0f Wh)", ah, ah * 48.0))
                        if summary.distanceKm >= 0.2 {
                            detailTile("实测单公里电耗", String(format: "%.1f Wh/km", (ah * 48.0) / summary.distanceKm))
                        }
                    }
                    if let peakW = summary.peakPowerWatts {
                        detailTile("峰值输出功率", String(format: "%.0f W", peakW))
                    }
                    if let maxDelta = summary.maxLoadDeltaMV {
                        detailTile("最大带载压差", "\(maxDelta) mV" + (summary.minLoadVoltage.map { String(format: " (最低 %.1fV)", $0) } ?? ""))
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(summary.startTime.formatted(date: .numeric, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let gpxURL = gpxExportURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: gpxURL) {
                        Label("导出 GPX", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .onAppear {
            let loaded = RidingManager.shared.loadTrackPoints(for: summary.id)
            points = loaded
            detailCamera = Self.cameraForPoints(loaded)
            gpxExportURL = RidingManager.shared.exportGPXFile(for: summary)
        }
    }

    private var telemetryChartCard: some View {
        let chartColor: Color = {
            switch selectedChartTab {
            case 1: return .orange
            case 2: return ConsumerTheme.chargeStart
            default: return ConsumerTheme.emeraldStart
            }
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("行程动态曲线")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Spacer()
                if hasBMSPowerCurve {
                    Picker("曲线类型", selection: $selectedChartTab) {
                        Text("速度").tag(0)
                        Text("功率 W").tag(1)
                        Text("总压 V").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 175)
                } else {
                    Text("速度 (km/h)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Chart {
                ForEach(Array(sampledChartPoints.enumerated()), id: \.offset) { _, pt in
                    let yVal: Double = {
                        switch selectedChartTab {
                        case 1: return pt.powerWatts ?? 0
                        case 2: return pt.voltageV ?? 0
                        default: return pt.speedKmh
                        }
                    }()
                    AreaMark(
                        x: .value("时间", pt.timestamp),
                        y: .value("数值", yVal)
                    )
                    .foregroundStyle(
                        LinearGradient(colors: [chartColor.opacity(0.30), chartColor.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                    )
                    LineMark(
                        x: .value("时间", pt.timestamp),
                        y: .value("数值", yVal)
                    )
                    .foregroundStyle(chartColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                }
            }
            .chartYScale(domain: .automatic(includesZero: selectedChartTab != 2))
            .frame(height: 165)
        }
        .padding(16)
        .consumerCard()
    }

    private func detailTile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .consumerCard()
    }

    private static func cameraForPoints(_ points: [TrackPoint]) -> MapCameraPosition {
        guard !points.isEmpty else { return .automatic }
        let coords = points.map(\.mapCoordinate)
        var minLat = coords[0].latitude, maxLat = coords[0].latitude
        var minLon = coords[0].longitude, maxLon = coords[0].longitude
        for c in coords {
            minLat = min(minLat, c.latitude)
            maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude)
            maxLon = max(maxLon, c.longitude)
        }
        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2.0,
            longitude: (minLon + maxLon) / 2.0
        )
        let span = MKCoordinateSpan(
            latitudeDelta: max((maxLat - minLat) * 1.45, 0.004),
            longitudeDelta: max((maxLon - minLon) * 1.45, 0.004)
        )
        return .region(MKCoordinateRegion(center: center, span: span))
    }
}
