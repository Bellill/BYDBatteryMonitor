import SwiftUI

// MARK: - 1. 全局视觉主题与卡片修饰器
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
        if (snap.validSOCExact ?? 100.0) <= prefs.lowBatteryWarningPercent {
            return LinearGradient(colors: [warnStart, warnEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        return LinearGradient(colors: [emeraldStart, emeraldEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func accentColor(for snap: BatterySnapshot?, prefs: VehiclePreferences) -> Color {
        guard let snap = snap else { return emeraldStart }
        if snap.hasHardwareFault || snap.isSubZeroChargingHazard { return faultStart }
        if snap.currentAmps > 0.25 { return chargeStart }
        if (snap.validSOCExact ?? 100.0) <= prefs.lowBatteryWarningPercent { return warnStart }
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

// MARK: - 2. 4-Tab 智能电池管家顶层容器
struct ContentView: View {
    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared

    @StateObject private var pageSwipe = PageSwipeCoordinator()
    @State private var selectedTab: Int = 0
    @State private var healthSubTab: Int = 0
    @State private var rideSubTab: Int = 0
    @State private var prefs: VehiclePreferences = VehiclePreferencesStore.load()

    @State private var showScannerSheet = false
    @State private var selectedAnomalyDetail: AnomalyEvent? = nil

    var body: some View {
        TabView(selection: $selectedTab) {
            BatteryHomeView(
                prefs: $prefs,
                onOpenScanner: { showScannerSheet = true },
                onJumpToChargingLedger: {
                    healthSubTab = 1
                    selectedTab = 1
                },
                onSelectAnomaly: { event in
                    selectedAnomalyDetail = event
                },
                pageSwipe: pageSwipe
            )
            .tabItem {
                Label("电池总览", systemImage: "bolt.batteryblock.fill")
            }
            .tag(0)

            HealthAndLedgerView(
                subTab: $healthSubTab,
                prefs: prefs,
                onSelectAnomaly: { event in
                    selectedAnomalyDetail = event
                },
                pageSwipe: pageSwipe
            )
            .tabItem {
                Label("健康与充电", systemImage: "heart.text.square.fill")
            }
            // 无活跃告警时显式传 nil 卸载系统 Tab 角标，避免 .badge(0) 在部分系统版本残留空红点
            .badge(intel.activeAnomalies.isEmpty ? nil : Text("\(intel.activeAnomalies.count)"))
            .tag(1)

            RideAndStatsView(
                subTab: $rideSubTab,
                prefs: prefs,
                onOpenScanner: { showScannerSheet = true },
                pageSwipe: pageSwipe
            )
            .tabItem {
                Label(ride.isRecording ? "骑行中" : "骑行统计", systemImage: "bicycle")
            }
            .tag(2)

            StewardToolsView(
                prefs: $prefs,
                onOpenScanner: { showScannerSheet = true },
                pageSwipe: pageSwipe
            )
            .tabItem {
                Label("管家工具", systemImage: "slider.horizontal.3")
            }
            .tag(3)
        }
        .tint(ConsumerTheme.emeraldStart)
        .background(
            GlobalPageSwipeInstaller(
                selectedTab: $selectedTab,
                healthSubTab: $healthSubTab,
                rideSubTab: $rideSubTab,
                coordinator: pageSwipe
            )
        )
        .onChange(of: selectedTab) { _, _ in
            pageSwipe.isListEditing = false
        }
        .onAppear {
            prefs = VehiclePreferencesStore.load()
            ble.reloadProfiles()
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

// MARK: - 3. 跨 Tab 复用公共组件（指标磁贴、充电倒计时卡、五要素异常诊断弹窗）
struct IconMetricCard: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String
    let subtitle: String

    var body: some View {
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
}

struct ChargingCountdownCard: View {
    let session: ActiveChargingSession
    @ObservedObject private var charging = ChargingAndCareManager.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15.0)) { context in
            let now = context.date
            let projSOC = session.projectedSOC(at: now)
            let leftMin = session.remainingMinutes(at: now)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.badge.clock.fill")
                            .foregroundStyle(ConsumerTheme.chargeStart)
                        Text("\(session.vehicleName) · 充电倒计时")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                            .lineLimit(1)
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
}

struct AnomalyDetailSheet: View {
    let event: AnomalyEvent
    var onAcknowledge: () -> Void
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared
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
                        Text(BatteryProfileStore.profile(for: event.deviceId)?.displayName ?? event.deviceName)
                            .font(.caption.bold())
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(event.timestamp.formatted(date: .numeric, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    diagnosticSection(index: "1", title: "发生了什么", content: event.whatHappened, highlight: color)
                    diagnosticSection(
                        index: "2",
                        title: "异常参数与原始读数",
                        content: event.triggerParameter + (event.rawFaultHex.map { "\nBMS 故障寄存器 (bytes 4..11): 0x\($0)" } ?? ""),
                        highlight: .primary
                    )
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

                    VStack(spacing: 10) {
                        Button {
                            onAcknowledge()
                            dismiss()
                        } label: {
                            Text("我已知晓本条告警（标为已读）")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(ConsumerTheme.emeraldStart, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        if intel.activeAnomalies.count > 1 {
                            Button {
                                let ids = intel.activeAnomalies.map(\.id)
                                for id in ids {
                                    intel.acknowledgeAnomaly(id)
                                }
                                dismiss()
                            } label: {
                                Text("全部标为已读并消除红点（共 \(intel.activeAnomalies.count) 项）")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(ConsumerTheme.emeraldStart)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(ConsumerTheme.emeraldStart.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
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
