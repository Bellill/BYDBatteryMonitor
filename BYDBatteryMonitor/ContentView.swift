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

    static func heroGradient(for snap: BatterySnapshot?, prefs: VehiclePreferences) -> LinearGradient {
        guard let snap = snap else {
            return LinearGradient(
                colors: [Color(red: 0.24, green: 0.28, blue: 0.35), Color(red: 0.15, green: 0.18, blue: 0.24)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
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
        if snap.currentAmps > 0.25 { return chargeStart }
        if (snap.socExact ?? 0) <= prefs.lowBatteryWarningPercent { return warnStart }
        return emeraldStart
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
                    .stroke(Color.primary.opacity(0.04), lineWidth: 0.8)
            )
    }
}

extension View {
    func consumerCard() -> some View {
        modifier(SoftCardModifier())
    }
}

// MARK: - 主视图
struct ContentView: View {
    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared

    @State private var prefs: VehiclePreferences = VehiclePreferencesStore.load()
    @State private var mapCamera: MapCameraPosition = .userLocation(fallback: .automatic)

    @State private var showScannerSheet = false
    @State private var showSettingsSheet = false
    @State private var showFullScreenMap = false
    @State private var showOdometerAlert = false
    @State private var odometerInput = ""
    @State private var showFinishConfirm = false
    @State private var showAllCellsDetail = false
    @State private var showTechDiag = false

    var body: some View {
        TabView {
            ridingCockpitTab
                .tabItem {
                    Label("爱车骑行", systemImage: "bicycle")
                }

            batteryStewardTab
                .tabItem {
                    Label("电池管家", systemImage: "bolt.batteryblock.fill")
                }

            footprintsTab
                .tabItem {
                    Label("行程足迹", systemImage: "map.fill")
                }
        }
        .tint(ConsumerTheme.emeraldStart)
        .onAppear {
            prefs = VehiclePreferencesStore.load()
            ride.requestLocationAndRefreshWeather()
        }
        .sheet(isPresented: $showScannerSheet) {
            BatteryScannerSheet()
        }
        .sheet(isPresented: $showSettingsSheet) {
            VehicleSettingsSheet(prefs: $prefs, onOpenScanner: {
                showSettingsSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showScannerSheet = true
                }
            })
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

    // MARK: - Tab 1: 爱车骑行
    private var ridingCockpitTab: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    cockpitTopHeader
                    if ride.forgotStopSuggested {
                        forgotStopBanner
                    }
                    cockpitGaugeCard
                    cockpitActionConsole
                    sportMetricsGrid
                    cockpitMapPreviewCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .confirmationDialog("结束本次骑行？", isPresented: $showFinishConfirm, titleVisibility: .visible) {
                Button("保存行程并结束") { ride.finishAndSaveRide() }
                Button("放弃本次记录", role: .destructive) { ride.discardRide() }
                Button("继续骑行", role: .cancel) {}
            } message: {
                Text(String(format: "本次已骑行 %.2f km，累计爬升 %.0f m", ride.currentTripKm, ride.tripClimbMeters))
            }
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

    private var cockpitTopHeader: some View {
        HStack(spacing: 10) {
            Button {
                if ble.boundDeviceUUIDString == nil {
                    showScannerSheet = true
                } else if !ble.isConnected {
                    ble.manualRefreshNow()
                } else {
                    showScannerSheet = true
                }
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill((ble.isConnected ? Color.green : Color.orange).opacity(0.2))
                            .frame(width: 20, height: 20)
                        Circle()
                            .fill(ble.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ble.latestSnapshot?.displayTitle(prefs: prefs) ?? prefs.vehicleNickname)
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(.primary)
                        Text(ble.isConnected ? "蓝牙实时在线 · 点此切换" : (ble.boundDeviceUUIDString == nil ? "点击搜索并绑定电池" : "点击重连电池"))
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
                HStack(spacing: 6) {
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
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            Button {
                showSettingsSheet = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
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
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 6, height: 6)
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
                    .stroke(
                        Color.primary.opacity(0.07),
                        style: StrokeStyle(lineWidth: 16, lineCap: .round)
                    )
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
                        HStack(spacing: 8) {
                            Image(systemName: snap.currentAmps > 0.25 ? "bolt.fill" : "bolt.batteryblock.fill")
                                .font(.caption)
                                .foregroundStyle(accent)
                            Text(String(format: "%.0f%%", soc))
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.08))
                                    Capsule()
                                        .fill(accent)
                                        .frame(width: geo.size.width * min(max(soc / 100.0, 0.06), 1.0))
                                }
                            }
                            .frame(width: 48, height: 7)
                            Text("约 \(snap.smartEstimatedRangeKm(prefs: prefs)) km")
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
                        LinearGradient(
                            colors: [ConsumerTheme.emeraldStart, ConsumerTheme.emeraldEnd],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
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
                Label("实时路线地图（已做道路纠偏）", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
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

    // MARK: - Tab 2: 电池管家
    private var batteryStewardTab: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    if charging.subZeroHazardActive {
                        subZeroSafetyBanner
                    }

                    energyHeroCard

                    if let session = charging.activeSession {
                        chargingCountdownCard(session)
                    }

                    if let snap = ble.latestSnapshot {
                        healthSummaryBanner(snap)
                        lifepo4CareCard(snap)
                        batteryVitalsGrid(snap)
                        cellEqualizerCard(snap)
                    } else {
                        friendlyEmptyBatteryCard
                    }

                    connectionFooterCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("电池管家")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showScannerSheet = true
                    } label: {
                        Label("搜索电池", systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption.bold())
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
        }
    }

    private var subZeroSafetyBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "snowflake.circle.fill")
                .font(.system(size: 32))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 3) {
                Text("低温充电析锂安全告警")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(.white)
                Text("当前电芯温度接近或低于 0°C，继续大电流充电可能损伤磷酸铁锂电芯，建议移至室内温暖环境再充。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(14)
        .background(
            LinearGradient(colors: [.red, Color(red: 0.78, green: 0.12, blue: 0.18)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
    }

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
                    Text(session.isLiveBLE ? "蓝牙直连监控" : "上楼离线推算中")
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

    private func lifepo4CareCard(_ snap: BatterySnapshot) -> some View {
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
                return "磷酸铁锂长期浅充易产生电量计漂移，建议近期充满至跳灯一次以触发高压被动均衡。"
            }
            let loadText = charging.careState.maxRecordedLoadDeltaMV.map { "历史最大带载压差 \($0) mV" } ?? "骑行时保持蓝牙连接可监测动态带载压差"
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

    private var energyHeroCard: some View {
        let snap = ble.latestSnapshot
        let soc = snap?.socExact ?? 0
        let rangeKm = snap?.smartEstimatedRangeKm(prefs: prefs) ?? 0

        return ZStack(alignment: .topTrailing) {
            Circle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 170, height: 170)
                .offset(x: 50, y: -60)

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snap?.displayTitle(prefs: prefs) ?? prefs.vehicleNickname)
                            .font(.system(.title3, design: .rounded, weight: .bold))
                            .foregroundStyle(.white)
                        Text(snap.map { "已绑定设备 \($0.deviceName)" } ?? (ble.boundDeviceName.map { "已绑定 \($0)" } ?? "尚未绑定蓝牙电池"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    Spacer()
                    Button {
                        if ble.boundDeviceUUIDString == nil {
                            showScannerSheet = true
                        } else {
                            ble.manualRefreshNow()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(ble.isConnected ? Color.green : Color.yellow)
                                .frame(width: 7, height: 7)
                            Text(ble.isConnected ? "实时 · 刷新" : (ble.boundDeviceUUIDString == nil ? "搜索电池" : "重连电池"))
                                .font(.system(size: 12, weight: .bold))
                            Image(systemName: ble.boundDeviceUUIDString == nil ? "magnifyingglass" : "arrow.clockwise")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.20), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if let snap = snap {
                    HStack(alignment: .lastTextBaseline) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(String(format: "%.1f", soc))
                                .font(.system(size: 52, weight: .heavy, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                            Text("%")
                                .font(.title2.bold())
                                .foregroundStyle(.white.opacity(0.85))
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            Text(snap.friendlyStateText)
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.20), in: Capsule())

                            Text("预计可骑 \(rangeKm) km")
                                .font(.system(.headline, design: .rounded, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.black.opacity(0.18))
                            Capsule()
                                .fill(Color.white)
                                .frame(width: geo.size.width * min(max(soc / 100.0, 0.04), 1.0))
                        }
                    }
                    .frame(height: 10)

                    HStack {
                        heroGlassStat("电池总压", String(format: "%.2f V", snap.totalVoltage))
                        Spacer()
                        heroGlassStat("实时功率", String(format: "%.0f W", snap.powerWatts))
                        Spacer()
                        heroGlassStat("剩余容量", String(format: "%.2f Ah", snap.remainingAh))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("连接两轮车智能锂电池")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("靠近电动车 1~2 米内，点击右上角“搜索电池”即可在设备列表中查找并连接您的车型电池。")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    .padding(.vertical, 8)
                }
            }
            .padding(20)
        }
        .background(ConsumerTheme.heroGradient(for: snap, prefs: prefs))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: ConsumerTheme.accentColor(for: snap, prefs: prefs).opacity(0.26), radius: 14, x: 0, y: 7)
    }

    private func heroGlassStat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
            Text(value)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }

    private func healthSummaryBanner(_ snap: BatterySnapshot) -> some View {
        let delta = snap.cellDeltaMV ?? 0
        let isHealthy = !snap.hasHardwareFault && delta <= 30
        let badgeColor: Color = snap.hasHardwareFault ? .red : (delta <= 30 ? ConsumerTheme.emeraldStart : .orange)
        let titleText: String = {
            if snap.hasHardwareFault { return "检测到电池保护板异常告警" }
            if delta <= 10 { return "电池健康状态极佳 · 电芯高度一致" }
            if delta <= 30 { return "电池状态良好 · 各串电芯工作正常" }
            return "电芯压差偏大，建议近期满充均衡一次"
        }()

        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(badgeColor.opacity(0.14))
                    .frame(width: 40, height: 40)
                Image(systemName: isHealthy ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(badgeColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(titleText)
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Text("当前静置/实时压差 \(delta) mV · 更新于 \(snap.timestamp.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .consumerCard()
    }

    private func batteryVitalsGrid(_ snap: BatterySnapshot) -> some View {
        let tempHint: String = {
            if snap.cellTempC < 5 { return "温度偏低，冬季可用容量略减" }
            if snap.cellTempC > 45 { return "温度偏高，注意散热" }
            return "处于理想工作温度区间"
        }()

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            iconMetricCard(
                icon: "bolt.fill",
                tint: .blue,
                title: "充放电流",
                value: String(format: "%+.2f A", snap.currentAmps),
                subtitle: "\(snap.friendlyStateText) · 额定 \(Int(snap.ratedAh))Ah"
            )
            iconMetricCard(
                icon: "thermometer.medium",
                tint: .orange,
                title: "电芯温度",
                value: String(format: "%.1f °C", snap.cellTempC),
                subtitle: tempHint
            )
            iconMetricCard(
                icon: "cpu.fill",
                tint: .purple,
                title: "主板与室外温度",
                value: String(format: "%.1f° / %@", snap.mosTempC, ride.outdoorTempC.map { String(format: "%.1f°C", $0) } ?? "--"),
                subtitle: "保护板温升监控正常"
            )
            iconMetricCard(
                icon: "waveform.path.ecg",
                tint: ConsumerTheme.emeraldStart,
                title: "健康度与循环",
                value: snap.sohPercent.map { String(format: "%.0f%%", $0) } ?? "100%",
                subtitle: "累计循环 \(snap.cycleCount ?? 0) 次"
            )
        }
    }

    private func cellEqualizerCard(_ snap: BatterySnapshot) -> some View {
        let validCells = snap.cellVoltages?.compactMap { $0 } ?? []
        let count = snap.cellCount ?? (validCells.isEmpty ? 15 : validCells.count)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("电芯均衡透视（\(count) 串锂电芯）")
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
                            Text(showAllCellsDetail ? "收起明细" : "各串明细")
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
                        let isMax = (maxV - minV >= 0.003) && abs(v - maxV) < 0.0005
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: isMax ? [.cyan, ConsumerTheme.emeraldStart] : [ConsumerTheme.emeraldStart, ConsumerTheme.emeraldEnd],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(height: 46 * ratio)
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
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
                            HStack(spacing: 10) {
                                Text(String(format: "第 %02d 串", idx + 1))
                                    .font(.system(size: 12, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 54, alignment: .leading)

                                GeometryReader { geo in
                                    let v = voltage ?? 0
                                    let ratio = min(max((v - 2.85) / (3.65 - 2.85), 0.06), 1.0)
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.07))
                                        Capsule()
                                            .fill(ConsumerTheme.emeraldStart.opacity(0.85))
                                            .frame(width: geo.size.width * ratio)
                                    }
                                }
                                .frame(height: 8)

                                Text(voltage.map { String(format: "%.3f V", $0) } ?? "--")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .frame(width: 58, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("靠近电动车完成一次完整同步后，将在此展示各串电芯一致性柱状图。")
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
                .font(.system(size: 46))
                .foregroundStyle(ConsumerTheme.emeraldStart)
            Text("搜索并连接您的锂电池")
                .font(.system(.headline, design: .rounded, weight: .bold))
            Text("请关闭微信后台可能占用蓝牙的电池小程序，走到电动车旁点击下方按钮，从列表中选择您的电池。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            Button {
                showScannerSheet = true
            } label: {
                Label("搜索附近的蓝牙电池", systemImage: "magnifyingglass")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsumerTheme.emeraldStart)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .consumerCard()
    }

    private var connectionFooterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(ble.connectionStatusText, systemImage: "dot.radiowaves.left.and.right")
                    .font(.system(.caption, design: .rounded, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showScannerSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "magnifyingglass")
                        Text("搜索 / 切换电池")
                    }
                    .font(.caption.bold())
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                }
                .buttonStyle(.plain)

                Divider().frame(height: 12)

                Button {
                    withAnimation { showTechDiag.toggle() }
                } label: {
                    Text(showTechDiag ? "收起详情" : "设备管理")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if showTechDiag {
                Text("通信日志：\(ble.lastLog)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if let sn = ble.latestSnapshot?.batterySN {
                    Text("电池序列号：\(sn)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    if ble.isConnected {
                        Button(role: .destructive) {
                            ble.disconnect()
                        } label: {
                            Text("断开当前连接")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    if ble.boundDeviceUUIDString != nil {
                        Button {
                            ble.unbindCurrentBattery()
                        } label: {
                            Text("解除绑定记忆")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                #if targetEnvironment(simulator)
                Button {
                    ble.injectSimulatorSample()
                } label: {
                    Label("注入实车样本数据（模拟器预览）", systemImage: "sparkles.rectangle.stack")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                #endif
            }
        }
        .padding(14)
        .consumerCard()
    }

    // MARK: - Tab 3: 行程足迹
    private var footprintsTab: some View {
        NavigationStack {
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
                            Text("在“爱车骑行”页点击开始骑行，每次出行的路线、功率曲线与耗电都会自动收录在这里。")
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
                        Button("备份管理") {
                            showSettingsSheet = true
                        }
                        .font(.caption.bold())
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                    .textCase(nil)
                    .padding(.horizontal, 4)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("行程足迹")
            .navigationBarTitleDisplayMode(.inline)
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
                .minimumScaleFactor(0.8)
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

// MARK: - V1.4 可搜索多车型蓝牙设备选择面板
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
                // 顶部筛选切换与实时连接反馈栏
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
                                ProgressView()
                                    .controlSize(.small)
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

                // 扫描结果列表
                Section {
                    if filteredDevices.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text(ble.isScanningList ? "正在检索附近的电池信号..." : "未找到匹配的蓝牙设备")
                                .font(.subheadline.bold())
                            Text("请确认微信后台已关闭占用蓝牙的电池小程序。若您的车型使用自定义蓝牙名称，可切换查看全部蓝牙设备。")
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
                    Text("支持搭载 Nordic UART (6E400001) 与 F403 串口协议的两轮车锂电池（常见前缀 FD / BYD / 亚迪等）。点击任意设备将自动校验服务兼容性。")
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
            .onAppear {
                ble.startInteractiveDeviceScan()
            }
            .onDisappear {
                ble.stopInteractiveDeviceScan()
            }
            .onChange(of: ble.latestSnapshot?.timestamp) { _, newValue in
                // 握手成功并收到首帧有效 BMS 数据后自动收起搜索面板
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

// MARK: - 爱车个性化、电耗自学习、备份防丢与系统自检设置页
struct VehicleSettingsSheet: View {
    @Binding var prefs: VehiclePreferences
    var onOpenScanner: (() -> Void)? = nil

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared

    @State private var draft: VehiclePreferences = .default
    @State private var qweatherHostInput: String = ""
    @State private var qweatherKeyInput: String = ""
    @State private var backupExportURL: URL?
    @State private var showBackupImporter = false
    @State private var importFeedbackMessage: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("爱车与蓝牙绑定设备") {
                    HStack {
                        Text("爱车昵称")
                        Spacer()
                        TextField("例如：我的小迪", text: $draft.vehicleNickname)
                            .multilineTextAlignment(.trailing)
                    }

                    HStack {
                        Text("当前绑定蓝牙")
                        Spacer()
                        Text(ble.boundDeviceName ?? "未绑定")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Button("搜索 / 切换") {
                            onOpenScanner?()
                        }
                        .font(.caption.bold())
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("满电实际可跑里程")
                            Spacer()
                            Text("\(Int(draft.fullChargeRangeKm)) km")
                                .font(.system(.headline, design: .rounded, weight: .bold))
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        Slider(value: $draft.fullChargeRangeKm, in: 30...130, step: 1)
                            .tint(ConsumerTheme.emeraldStart)

                        if let learnedRate = charging.careState.learnedAhPerKm,
                           let learnedKm = charging.careState.learnedFullRangeKm(ratedAh: ble.latestSnapshot?.ratedAh ?? 24.0) {
                            HStack {
                                Text(String(format: "近期实测 %.2f Ah/km（样本 %.1f km）", learnedRate, charging.careState.learnedSampleKm))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("一键应用 \(learnedKm) km") {
                                    draft.fullChargeRangeKm = Double(learnedKm)
                                }
                                .font(.caption.bold())
                                .buttonStyle(.borderedProminent)
                                .tint(ConsumerTheme.emeraldStart)
                            }
                            .padding(.top, 2)
                        } else {
                            Text("提示：连着电池骑行满 1 km 并保存行程后，这里会自动算出实测能耗供一键校准。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    Toggle("冬季低温续航智能折算", isOn: $draft.winterTempCompensation)
                } header: {
                    Text("续航里程精准校准与自学习")
                }

                Section("智能骑行与铁锂充电推算") {
                    Toggle("红绿灯路口自动暂停计时", isOn: $draft.autoPauseEnabled)
                    Toggle("离车忘关提醒与自动裁剪静止时长", isOn: $draft.forgotStopReminderEnabled)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("铁锂充电末端均衡预留")
                            Spacer()
                            Text("\(Int(draft.chargingTailMinutes)) 分钟")
                                .font(.subheadline.bold())
                                .foregroundStyle(ConsumerTheme.chargeStart)
                        }
                        Slider(value: $draft.chargingTailMinutes, in: 10...50, step: 5)
                            .tint(ConsumerTheme.chargeStart)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("低电量变色提醒线")
                            Spacer()
                            Text("\(Int(draft.lowBatteryWarningPercent))%")
                                .font(.subheadline.bold())
                                .foregroundStyle(.orange)
                        }
                        Slider(value: $draft.lowBatteryWarningPercent, in: 10...35, step: 5)
                            .tint(.orange)
                    }
                }

                Section {
                    if let url = backupExportURL {
                        ShareLink(item: url) {
                            Label("导出并保存全量备份文件 (.json)", systemImage: "square.and.arrow.up.fill")
                                .fontWeight(.semibold)
                        }
                    } else {
                        Button {
                            backupExportURL = ride.exportFullBackupFile()
                        } label: {
                            Label("生成全量历史轨迹与里程备份包", systemImage: "externaldrive.badge.plus")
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
                    Text("数据防丢备份（防 7 天证书误删重装）")
                }

                Section {
                    TextField("API Host（留空则默认使用免密钥 Open-Meteo）", text: $qweatherHostInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    SecureField("API Key（仅保存在手机本地，不随代码上传）", text: $qweatherKeyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    if let note = ride.lastWeatherFallbackNote {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("和风天气高精源（可选，异常自动降级）")
                } footer: {
                    Text("未填写或和风接口不可用时，会自动降级至免密钥的 Open-Meteo 实时天气接口。")
                }

                Section("系统通道状态自检") {
                    HStack {
                        Text("当前生效气象数据源")
                            .font(.caption)
                        Spacer()
                        Text(ride.activeWeatherSource)
                            .font(.caption.bold())
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                    }
                    diagRow(
                        title: "App Groups 桌面组件共享容器",
                        ok: SharedSnapshotStore.isAppGroupActive,
                        okText: "已挂载",
                        warnText: "个人证书已降级沙盒"
                    )
                    diagRow(
                        title: "灵动岛 / 锁屏实时活动配置",
                        ok: charging.isLiveActivityPlistEnabled,
                        okText: "已启用",
                        warnText: "需在 Info 开启 Supports Live Activities"
                    )
                    HStack {
                        Text("充满与低温本地推送通知")
                            .font(.caption)
                        Spacer()
                        if charging.notificationAuthorized {
                            Text("已授权")
                                .font(.caption.bold())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        } else {
                            Button("点击开启授权") {
                                charging.requestNotificationPermission()
                            }
                            .font(.caption.bold())
                        }
                    }
                }
            }
            .navigationTitle("爱车与续航设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        prefs = draft
                        VehiclePreferencesStore.save(draft)
                        QWeatherConfig.saveOverride(host: qweatherHostInput, key: qweatherKeyInput)
                        ride.requestLocationAndRefreshWeather()
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        let added = try ride.importFullBackup(from: url)
                        draft = VehiclePreferencesStore.load()
                        prefs = draft
                        importFeedbackMessage = "恢复成功！新增合并 \(added) 条行程记录。"
                    } catch {
                        importFeedbackMessage = "备份解析失败：\(error.localizedDescription)"
                    }
                case .failure(let err):
                    importFeedbackMessage = "取消或读取失败：\(err.localizedDescription)"
                }
            }
            .onAppear {
                draft = prefs
                qweatherHostInput = QWeatherConfig.effectiveHost
                qweatherKeyInput = QWeatherConfig.effectiveKey
            }
        }
    }

    private func diagRow(title: String, ok: Bool, okText: String, warnText: String) -> some View {
        HStack {
            Text(title)
                .font(.caption)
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
                        detailTile("本次消耗容量", String(format: "%.2f Ah", ah))
                        if summary.distanceKm >= 0.2 {
                            detailTile("实测百公里电耗", String(format: "%.1f Ah/100km", (ah / summary.distanceKm) * 100.0))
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
                        LinearGradient(
                            colors: [chartColor.opacity(0.30), chartColor.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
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
