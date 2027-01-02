import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Tab 3: 管家工具（多电池独立档案、续航与通勤配置、全量备份与红点自检沙盒）
struct StewardToolsView: View {
    @Binding var prefs: VehiclePreferences
    var onOpenScanner: () -> Void
    @ObservedObject var pageSwipe: PageSwipeCoordinator = PageSwipeCoordinator()

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared
    #if DEBUG
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared
    #endif

    @State private var editingProfile: BatteryDeviceProfile? = nil
    @State private var qweatherHostInput: String = ""
    @State private var qweatherKeyInput: String = ""
    @State private var weatherSavedHint: String? = nil
    @State private var backupExportURL: URL?
    @State private var showBackupImporter = false
    @State private var importFeedbackMessage: String?
    #if DEBUG
    @State private var showSandboxExpanded = false
    #endif

    private var activeNicknameBinding: Binding<String> {
        Binding(
            get: { ble.activeProfile?.customNickname ?? prefs.vehicleNickname },
            set: { newVal in
                if var p = ble.activeProfile {
                    p.customNickname = newVal
                    ble.updateBatteryProfile(p)
                }
                prefs.vehicleNickname = newVal
            }
        )
    }

    private var activeFullRangeBinding: Binding<Double> {
        Binding(
            get: { ble.activeProfile?.fullChargeRangeKm ?? prefs.fullChargeRangeKm },
            set: { newVal in
                if var p = ble.activeProfile {
                    p.fullChargeRangeKm = newVal
                    ble.updateBatteryProfile(p)
                }
                prefs.fullChargeRangeKm = newVal
            }
        )
    }

    private var activeCommuteKmBinding: Binding<Double> {
        Binding(
            get: { ble.activeProfile?.dailyCommuteRoundTripKm ?? prefs.dailyCommuteRoundTripKm },
            set: { newVal in
                if var p = ble.activeProfile {
                    p.dailyCommuteRoundTripKm = newVal
                    ble.updateBatteryProfile(p)
                }
                prefs.dailyCommuteRoundTripKm = newVal
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                // --- 模块 1：多电池独立档案管理 ---
                Section {
                    if ble.savedProfiles.isEmpty {
                        HStack {
                            Text("暂未保存任何电池档案")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("搜索绑定") {
                                onOpenScanner()
                            }
                            .font(.caption.bold())
                            .buttonStyle(.borderedProminent)
                            .tint(ConsumerTheme.emeraldStart)
                        }
                    } else {
                        ForEach(ble.savedProfiles) { profile in
                            profileRow(profile)
                        }

                        Button {
                            onOpenScanner()
                        } label: {
                            Label("搜索 / 添加另一块电池", systemImage: "plus.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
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
                                Button("解除默认自动重连") {
                                    ble.unbindCurrentBattery()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("多电池独立档案管理（共 \(ble.savedProfiles.count) 块）")
                } footer: {
                    Text("点击任意电池可切换查看其独立电量快照、健康曲线与充电账本；长按桌面小组件也可固定锁定显示其中某块电池。")
                }

                // --- 模块 2：当前激活电池的续航与通勤参数 ---
                Section {
                    HStack {
                        Text("当前电池名称")
                        Spacer()
                        TextField("例如：通勤主电", text: activeNicknameBinding)
                            .multilineTextAlignment(.trailing)
                    }

                    Toggle("启用 EWMA 实测能耗自学习", isOn: $prefs.useAutoLearnedRange)

                    let care = ble.activeProfile?.careState ?? charging.careState
                    let rated = ble.activeProfile?.ratedAh ?? ble.latestSnapshot?.ratedAh ?? 24.0
                    if let whKm = care.ewmaWhPerKm,
                       let learnedKm = care.learnedFullRangeKm(ratedAh: rated) {
                        HStack {
                            Text(String(format: "本电池实测 %.1f Wh/km（%.1f km 样本）", whKm, care.learnedSampleKm))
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
                            Text("本电池满电基准续航")
                            Spacer()
                            Text("\(Int(activeFullRangeBinding.wrappedValue)) km")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        Slider(value: activeFullRangeBinding, in: 30...140, step: 1)
                            .tint(ConsumerTheme.emeraldStart)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("本电池日常通勤往返")
                            Spacer()
                            let km = activeCommuteKmBinding.wrappedValue
                            Text(km < 1 ? "未开启" : "\(Int(km)) km")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundStyle(.blue)
                        }
                        Slider(value: activeCommuteKmBinding, in: 0...80, step: 1)
                            .tint(.blue)
                    }

                    Toggle("冬季铁锂低温连续折算", isOn: $prefs.winterTempCompensation)
                } header: {
                    Text("当前电池（\(ble.activeProfile?.displayName ?? prefs.vehicleNickname)）续航与通勤")
                }

                // --- 模块 3：全局骑行、充电与电价设置 ---
                Section("骑行启停、充电参数与电价（全局）") {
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

                // --- 模块 4：全量数据防丢备份 ---
                Section {
                    if let url = backupExportURL {
                        ShareLink(item: url) {
                            Label("分享并保存 V1.6 全量备份包 (.json)", systemImage: "square.and.arrow.up.fill")
                                .fontWeight(.semibold)
                        }
                    } else {
                        Button {
                            backupExportURL = ride.exportFullBackupFile()
                        } label: {
                            Label("生成全量备份包（含多电池档案/账本/行程）", systemImage: "externaldrive.badge.plus")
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
                    Text("数据防丢整包备份（兼容旧版导入）")
                }

                // --- 模块 5：双源室外气象配置 ---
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

                // --- 模块 6：系统通道状态自检 ---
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

                #if DEBUG
                // --- 模块 7：多电池与红点消除自检模拟沙盒 ---
                Section {
                    DisclosureGroup("功能验收模拟沙盒（含红点自动自检与一键清告警）", isExpanded: $showSandboxExpanded) {
                        HStack {
                            Text("当前底部栏活跃红点计数")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(intel.activeAnomalies.isEmpty ? ConsumerTheme.emeraldStart : Color.red)
                                    .frame(width: 8, height: 8)
                                Text(intel.activeAnomalies.isEmpty ? "0（无红点）" : "\(intel.activeAnomalies.count) 项活跃告警")
                                    .font(.caption.bold())
                                    .foregroundStyle(intel.activeAnomalies.isEmpty ? ConsumerTheme.emeraldStart : .red)
                            }
                        }

                        Button {
                            ble.runRedDotSandboxSelfTest()
                        } label: {
                            HStack(spacing: 6) {
                                if ble.isRunningSandboxSelfTest {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "play.circle.fill")
                                }
                                Text(ble.isRunningSandboxSelfTest ? "正在演示红点亮起与自动消除..." : "自动自检：触发红点 → 2秒后自动消除")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(ConsumerTheme.chargeStart)
                        }
                        .disabled(ble.isRunningSandboxSelfTest)

                        Button {
                            ble.resetTestAlertsAndRestoreHealthy()
                            ble.sandboxSelfTestMessage = "已手动清空全部测试告警、红点角标与模拟压差。"
                        } label: {
                            Label("一键清空测试告警并恢复健康状态", systemImage: "checkmark.shield.fill")
                                .font(.caption.bold())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }

                        if let testMsg = ble.sandboxSelfTestMessage {
                            Text(testMsg)
                                .font(.caption2)
                                .foregroundStyle(intel.activeAnomalies.isEmpty ? ConsumerTheme.emeraldStart : .orange)
                                .padding(.vertical, 2)
                        }

                        Divider()

                        ForEach(DebugSampleScenario.allCases) { scenario in
                            Button {
                                ble.sandboxSelfTestMessage = nil
                                ble.injectDebugScenario(scenario)
                            } label: {
                                Label(scenario.rawValue, systemImage: "sparkles")
                                    .font(.caption)
                            }
                        }
                        Text("提示：测试完任意极端故障场景后，点上方绿色“一键清空测试告警”即可同步撤下底部红点、首页红横幅与模拟充电灵动岛。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.bold())
                }
                #endif
            }
            .pageSwipeMotion(pageSwipe)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("管家工具与设置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $editingProfile) { profile in
                BatteryProfileEditorSheet(profile: profile) { updated in
                    ble.updateBatteryProfile(updated)
                    prefs = VehiclePreferencesStore.load()
                } onDelete: { target in
                    ble.deleteBatteryProfile(target)
                    prefs = VehiclePreferencesStore.load()
                }
            }
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        let added = try ride.importFullBackup(from: url)
                        prefs = VehiclePreferencesStore.load()
                        importFeedbackMessage = "恢复成功！新增合并 \(added) 条行程及多电池档案。"
                    } catch {
                        importFeedbackMessage = "备份解析失败：\(error.localizedDescription)"
                    }
                case .failure(let err):
                    importFeedbackMessage = "取消或读取失败：\(err.localizedDescription)"
                }
            }
            .onAppear {
                ble.reloadProfiles()
                qweatherHostInput = QWeatherConfig.effectiveHost
                qweatherKeyInput = QWeatherConfig.effectiveKey
                // 若当前有未清除的测试红点，进入管家工具时自动展开沙盒方便一键清理
                #if DEBUG
                if !intel.activeAnomalies.isEmpty {
                    showSandboxExpanded = true
                }
                #endif
            }
        }
    }

    private func profileRow(_ profile: BatteryDeviceProfile) -> some View {
        let isCurrent = (profile.deviceId == (ble.latestSnapshot?.deviceId ?? ble.activeProfileId))
        let isLiveBLE = ble.isConnected && ble.boundDeviceUUIDString == profile.deviceId
        let cachedSnap = SharedSnapshotStore.load(for: profile.deviceId)
        let socStr = cachedSnap?.socExact.map { String(format: "%.0f%%", $0) } ?? "--"

        return HStack(spacing: 10) {
            Button {
                ble.switchViewingProfile(to: profile)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isCurrent ? ConsumerTheme.emeraldStart : .secondary)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(profile.displayName)
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .foregroundStyle(.primary)
                            if isLiveBLE {
                                Text("蓝牙在线")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green, in: Capsule())
                            } else if isCurrent {
                                Text("当前查看")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(ConsumerTheme.emeraldStart)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                            }
                        }

                        Text("余电 \(socStr) · \(Int(profile.ratedAh))Ah · 基准 \(Int(profile.fullChargeRangeKm))km · \(profile.shortIdentifierText)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                editingProfile = profile
            } label: {
                Text("编辑")
                    .font(.caption.bold())
                    .foregroundStyle(ConsumerTheme.chargeStart)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsumerTheme.chargeStart.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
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

// MARK: - 2. 单块电池独立档案详情与参数编辑弹窗
struct BatteryProfileEditorSheet: View {
    @State var profile: BatteryDeviceProfile
    var onSave: (BatteryDeviceProfile) -> Void
    var onDelete: (BatteryDeviceProfile) -> Void

    @State private var showDeleteConfirm = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("独立身份与规格") {
                    HStack {
                        Text("自定义名称")
                        Spacer()
                        TextField(profile.bleRawName, text: $profile.customNickname)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("蓝牙广播名")
                        Spacer()
                        Text(profile.bleRawName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let sn = profile.batterySN {
                        HStack {
                            Text("电池出厂 SN")
                            Spacer()
                            Text(sn)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("规格与串数")
                        Spacer()
                        Text(String(format: "%.1f Ah · %d 串磷酸铁锂", profile.ratedAh, profile.cellCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("本电池专属续航与通勤参数") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("满电基准续航")
                            Spacer()
                            Text("\(Int(profile.fullChargeRangeKm)) km")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        Slider(value: $profile.fullChargeRangeKm, in: 30...140, step: 1)
                            .tint(ConsumerTheme.emeraldStart)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("日常通勤往返距离")
                            Spacer()
                            Text(profile.dailyCommuteRoundTripKm < 1 ? "未开启" : "\(Int(profile.dailyCommuteRoundTripKm)) km")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundStyle(.blue)
                        }
                        Slider(value: $profile.dailyCommuteRoundTripKm, in: 0...80, step: 1)
                            .tint(.blue)
                    }
                }

                Section("独立 EWMA 自学习状态") {
                    if let whKm = profile.careState.ewmaWhPerKm {
                        HStack {
                            Text("实测动态能耗")
                            Spacer()
                            Text(String(format: "%.1f Wh/km（累计 %.1f km）", whKm, profile.careState.learnedSampleKm))
                                .font(.caption.bold())
                                .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        Button("重置本电池自学习能耗基线") {
                            profile.careState.ewmaAhPerKm = nil
                            profile.careState.ewmaWhPerKm = nil
                            profile.careState.learnedAhPerKm = nil
                            profile.careState.learnedSampleKm = 0
                            profile.careState.learnedTripCount = 0
                        }
                        .font(.caption)
                    } else {
                        Text("尚未积累带电骑行样本，骑行满 1 km 后将独立为该电池训练能耗。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button("删除此电池档案与本地快照", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
            }
            .navigationTitle("编辑电池档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(profile)
                        dismiss()
                    }
                    .bold()
                }
            }
            .confirmationDialog("确认移除“\(profile.displayName)”？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("确认删除档案", role: .destructive) {
                    onDelete(profile)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后将清除该电池的独立配置与缓存快照（下次重新蓝牙连接时可重新建档）。")
            }
        }
    }
}
