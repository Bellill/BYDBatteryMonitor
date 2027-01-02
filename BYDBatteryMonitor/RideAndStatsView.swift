import SwiftUI
import MapKit
import Charts

// MARK: - 1. Tab 2: 骑行与统计（分段：实时码表 | 行程足迹）
struct RideAndStatsView: View {
    @Binding var subTab: Int
    let prefs: VehiclePreferences
    var onOpenScanner: () -> Void
    @ObservedObject var pageSwipe: PageSwipeCoordinator = PageSwipeCoordinator()
    @State private var pendingDeleteRide: RideSummary? = nil

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared

    @State private var mapCamera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var showFullScreenMap = false
    @State private var showOdometerAlert = false
    @State private var odometerInput = ""
    @State private var showFinishConfirm = false
    @State private var filterCurrentBatteryTripsOnly = false

    private var currentDeviceId: String? {
        ble.latestSnapshot?.deviceId ?? ble.activeProfileId
    }

    private var activeEffectivePrefs: VehiclePreferences {
        ble.activeProfile?.effectivePreferences(base: prefs) ?? prefs
    }

    private var displayedRideSummaries: [RideSummary] {
        if filterCurrentBatteryTripsOnly && ble.savedProfiles.count > 1 {
            return ride.rideSummaries(for: currentDeviceId)
        }
        return ride.rideSummaries
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AnimatedCapsuleSegmentBar(
                    selection: $subTab,
                    items: [
                        CapsuleSegmentItem(
                            id: 0,
                            title: ride.isRecording ? "实时码表 · 记录中" : "实时骑行码表",
                            statusDotColor: ride.isRecording ? .green : nil
                        ),
                        CapsuleSegmentItem(
                            id: 1,
                            title: "行程足迹",
                            badgeCount: displayedRideSummaries.count
                        )
                    ]
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Group {
                    if subTab == 0 {
                        ridingCockpitScrollView
                    } else {
                        footprintsListView
                    }
                }
                .pageSwipeMotion(pageSwipe)
                .onChange(of: subTab) { _, _ in
                    pageSwipe.isListEditing = false
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("骑行与能耗统计")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("结束本次骑行？", isPresented: $showFinishConfirm, titleVisibility: .visible) {
                Button("保存行程并更新本电池能耗") { ride.finishAndSaveRide() }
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
            .fullScreenCover(isPresented: $showFullScreenMap) {
                FullScreenRideMapView(
                    ride: ride,
                    snapshot: ble.latestSnapshot,
                    prefs: activeEffectivePrefs,
                    mapCamera: $mapCamera
                )
            }
        }
    }

    // MARK: - 实时骑行座舱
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
        let effPrefs = activeEffectivePrefs
        let accent = ConsumerTheme.accentColor(for: ble.latestSnapshot, prefs: effPrefs)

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
                        .lineLimit(1)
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
                        .minimumScaleFactor(0.65)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                    Text("km/h")
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .offset(y: -8)

                VStack {
                    Spacer()
                    if let snap = ble.latestSnapshot {
                        let socText = snap.validSOCExact.map { String(format: "%.0f%%", $0) } ?? "--%"
                        let activeCare = ble.activeProfile?.careState ?? charging.careState
                        let pred = RangePredictionEngine.predict(snapshot: snap, prefs: effPrefs, care: activeCare)
                        HStack(spacing: 8) {
                            Image(systemName: snap.currentAmps > 0.25 ? "bolt.fill" : "bolt.batteryblock.fill")
                                .font(.caption)
                                .foregroundStyle(accent)
                            Text(socText)
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                            Text("约 \(pred.expectedKm) km (\(pred.conservativeKm)~\(pred.ecoKm))")
                                .font(.system(.caption, design: .rounded, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.045), in: Capsule())
                    } else {
                        Button {
                            onOpenScanner()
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
            .frame(width: 232, height: 222)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(String(format: "当前时速 %.1f 公里每小时", ride.currentSpeedKmh))

            Divider().opacity(0.6)

            HStack(spacing: 0) {
                cockpitBottomStat(title: "本次里程", value: String(format: "%.2f", ride.currentTripKm), unit: "km")
                Divider().frame(height: 28)
                cockpitBottomStat(title: "有效时长", value: ContentView.formatDuration(ride.elapsedSeconds), unit: "")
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
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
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
            .accessibilityLabel("屏幕常亮，当前\(ride.keepScreenOn ? "已开启" : "已关闭")")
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
            IconMetricCard(
                icon: "speedometer",
                tint: .indigo,
                title: "平均 / 最高时速",
                value: String(format: "%.1f / %.1f", ride.tripAvgSpeedKmh, ride.tripMaxSpeedKmh),
                subtitle: prefs.autoPauseEnabled ? "支持等灯自动暂停" : "单位 km/h"
            )
            IconMetricCard(
                icon: "mountain.2.fill",
                tint: .teal,
                title: "本次爬升 / 海拔",
                value: String(format: "+%.0f m", ride.tripClimbMeters),
                subtitle: "当前海拔 \(ride.currentAltitudeMeters.map { String(format: "%.0f m", $0) } ?? "--")"
            )
            IconMetricCard(
                icon: "thermometer.medium",
                tint: .orange,
                title: "室外 / 电池温度",
                value: "\(outTempText) / \(cellTempText)",
                subtitle: powerText
            )
            IconMetricCard(
                icon: "trophy.fill",
                tint: .yellow,
                title: "历史最高时速",
                value: String(format: "%.1f km/h", ride.liveBestMaxSpeedKmh),
                subtitle: String(format: "累计总爬升 %.0f m", ride.liveTotalClimbMeters)
            )
        }
    }

    // 绑定预纠偏坐标缓存 activePolylineCoordinates，消除每秒计时重绘触发的 O(N) GCJ-02 重复计算
    private var cockpitMapPreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("实时路线地图（国内道路纠偏）", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Spacer()
                if !ride.activePolylineCoordinates.isEmpty {
                    Text("\(ride.activePolylineCoordinates.count) 点")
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
                if ride.activePolylineCoordinates.count >= 2 {
                    MapPolyline(coordinates: ride.activePolylineCoordinates)
                        .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                }
                if let firstCoord = ride.activePolylineCoordinates.first {
                    Marker("出发点", coordinate: firstCoord)
                        .tint(.green)
                }
            }
            .frame(height: 195)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(14)
        .consumerCard()
    }

    // MARK: - 历史行程足迹列表（支持按关联电池过滤）
    private var footprintsListView: some View {
        let items = displayedRideSummaries
        let titleName = activeEffectivePrefs.vehicleNickname

        return List {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(titleName) · 累计总里程")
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
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bicycle.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(ConsumerTheme.emeraldStart.opacity(0.8))
                        Text("暂无匹配的骑行足迹")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        Text("连着电池骑行并保存行程后，不仅能回放路线与功率曲线，还会自动训练对应电池的独立 EWMA 续航模型。")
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
                    ForEach(items) { summary in
                        ZStack {
                            NavigationLink {
                                RideTrackDetailView(summary: summary)
                            } label: {
                                EmptyView()
                            }
                            .opacity(0)

                            rideHistoryCard(summary)
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                pendingDeleteRide = summary
                            } label: {
                                Label("删除此条行程", systemImage: "trash")
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                    .onDelete { indexSet in
                        for idx in indexSet {
                            ride.deleteRideSummary(items[idx])
                        }
                    }
                }
            } header: {
                HStack {
                    Text("行程记录（\(items.count)）")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if ble.savedProfiles.count > 1 {
                        Button {
                            filterCurrentBatteryTripsOnly.toggle()
                        } label: {
                            Text(filterCurrentBatteryTripsOnly ? "仅当前电池" : "全部电池行程")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                    }
                    if !items.isEmpty {
                        Button(pageSwipe.isListEditing ? "完成" : "管理") {
                            withAnimation(.snappy) { pageSwipe.isListEditing.toggle() }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(pageSwipe.isListEditing ? .red : ConsumerTheme.emeraldStart)
                        .padding(.leading, 8)
                    }
                }
                .textCase(nil)
            }
        }
        .environment(\.editMode, .constant(pageSwipe.isListEditing ? .active : .inactive))
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .confirmationDialog("删除这条骑行记录？", isPresented: Binding(get: { pendingDeleteRide != nil }, set: { if !$0 { pendingDeleteRide = nil } }), titleVisibility: .visible) {
            Button("删除并重算总里程", role: .destructive) {
                if let target = pendingDeleteRide { ride.deleteRideSummary(target) }
                pendingDeleteRide = nil
            }
            Button("取消", role: .cancel) { pendingDeleteRide = nil }
        } message: {
            Text("删除后将同步回滚累计总里程并重新校准电池 EWMA 能耗模型。")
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
        let battBadge: String? = {
            if let bid = rec.batteryDeviceId, let p = BatteryProfileStore.profile(for: bid) {
                return p.displayName
            }
            return rec.batteryDisplayName
        }()

        return VStack(alignment: .leading, spacing: 12) {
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
                        HStack(spacing: 6) {
                            Text(rec.startTime.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                            if ble.savedProfiles.count > 1, let badge = battBadge {
                                Text(badge)
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(ConsumerTheme.emeraldStart)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                                    .lineLimit(1)
                            }
                        }
                        Text("有效用时 \(ContentView.formatDuration(rec.elapsedSeconds))")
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
        .accessibilityElement(children: .combine)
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
}

// MARK: - 2. 全屏骑行地图模态页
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
                if ride.activePolylineCoordinates.count >= 2 {
                    MapPolyline(coordinates: ride.activePolylineCoordinates)
                        .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                }
                if let firstCoord = ride.activePolylineCoordinates.first {
                    Marker("出发点", coordinate: firstCoord)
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
                        Text(snap.validSOCExact.map { String(format: "%.0f%%", $0) } ?? "--%")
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
                .accessibilityLabel("关闭全屏地图")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
    }
}

// MARK: - 3. 历史单次轨迹地图回放、机电曲线与 GPX 导出详情页
struct RideTrackDetailView: View {
    let summary: RideSummary

    @State private var points: [TrackPoint] = []
    @State private var cachedMapCoordinates: [CLLocationCoordinate2D] = []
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

    private var nominalVoltage: Double {
        if let bid = summary.batteryDeviceId, let p = BatteryProfileStore.profile(for: bid) {
            return Double(max(4, p.cellCount)) * 3.2
        }
        return 48.0
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                Map(position: $detailCamera) {
                    if cachedMapCoordinates.count >= 2 {
                        MapPolyline(coordinates: cachedMapCoordinates)
                            .stroke(ConsumerTheme.emeraldStart, lineWidth: 5)
                    }
                    if let first = cachedMapCoordinates.first {
                        Marker("起点", coordinate: first)
                            .tint(.green)
                    }
                    if let last = cachedMapCoordinates.last, cachedMapCoordinates.count >= 2 {
                        Marker("终点", coordinate: last)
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
                        HStack(spacing: 6) {
                            Text("行程总距离")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let bName = (summary.batteryDeviceId.flatMap { BatteryProfileStore.profile(for: $0)?.displayName } ?? summary.batteryDisplayName) {
                                Text(bName)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(ConsumerTheme.emeraldStart)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                            }
                        }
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
                        detailTile("本次消耗容量", String(format: "%.2f Ah (约 %.0f Wh)", ah, ah * nominalVoltage))
                        if summary.distanceKm >= 0.2 {
                            detailTile("实测单公里电耗", String(format: "%.1f Wh/km", (ah * nominalVoltage) / summary.distanceKm))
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
            let coords = loaded.map(\.mapCoordinate)
            cachedMapCoordinates = coords
            detailCamera = Self.cameraForCoordinates(coords)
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
            .animation(.easeInOut(duration: 0.2), value: selectedChartTab)
            .accessibilityLabel("行程动态曲线图")
        }
        .padding(16)
        .consumerCard()
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { val in
                    guard hasBMSPowerCurve, abs(val.translation.width) > abs(val.translation.height) * 1.3 else { return }
                    if val.translation.width < -36, selectedChartTab < 2 {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.snappy) { selectedChartTab += 1 }
                    } else if val.translation.width > 36, selectedChartTab > 0 {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.snappy) { selectedChartTab -= 1 }
                    }
                }
        )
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
        .accessibilityElement(children: .combine)
    }

    private static func cameraForCoordinates(_ coords: [CLLocationCoordinate2D]) -> MapCameraPosition {
        guard !coords.isEmpty else { return .automatic }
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
