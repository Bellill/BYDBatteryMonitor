
# BYDBatteryMonitor — 两轮车锂电池 BMS 管家与智能骑行码表 (iOS)

一款基于 **SwiftUI + CoreBluetooth + WidgetKit + ActivityKit** 原生开发的两轮电动车智能锂电池监控与骑行轨迹应用。纯本地蓝牙直连电池保护板（BMS），无后台服务器、不上传位置与车辆隐私数据，支持桌面/锁屏小组件、离线推算充电灵动岛以及机电融合骑行记录。

---
## 实机界面预览

| 爱车骑行座舱 | 电池管家与均衡谱 | 行程与机电曲线 | 桌面与锁屏组件 |
| :---: | :---: | :---: | :---: |
| <img src="screenshots/cockpit.png" width="200" /> | <img src="screenshots/battery.png" width="200" /> | <img src="screenshots/footprints.png" width="200" /> | <img src="screenshots/widgets.jpg" width="200" /> |

## 核心功能特性

### 1. 蓝牙 BMS 深度监控与多车型扫描
- **可视化蓝牙搜索列表**：支持按蓝牙名称、出厂 SN 序列号尾号或 UUID 实时搜索过滤，提供「推荐 BMS 电池 / 附近全部蓝牙」双模式切换及 RSSI 信号强度排序，首次绑定后支持启动无感秒连。
- **毫伏级电芯透视**：实时读取精确电量（SOC 0.1%）、健康度（SOH）、总电压、充放电电流、实时功率（W）、剩余/额定容量（Ah）、电芯与主板（MOS）双路温度、循环次数及 **1~24 串单体电压均衡谱**。
- **磷酸铁锂专属养护**：支持零度低温充电析锂风险告警、满充均衡周期跟踪提醒、以及骑行大电流放电下的动态带载压差捕捉。
- **前后台智能省电调度**：前台 3 秒高频同步；锁屏骑行后台自动降频至 15 秒低功耗采样；退至后台且未骑行时 10 秒自动释放单路蓝牙连接。

### 2. 沉浸式骑行座舱与机电曲线
- **240° 动态圆弧码表**：实时展示 GPS 车速、平均/最高时速、气压计（`CMAltimeter`）迟滞滤波爬升高度、有效时长与累计总里程。
- **国内道路火星坐标纠偏**：内置本地 `WGS-84 -> GCJ-02` 坐标转换算法，修正中国大陆街道底图轨迹偏移；导出国际通用 `.gpx` 文件时保留原始 WGS-84 坐标。
- **智能启停与忘关保护**：支持红绿灯路口静止满 8 秒自动暂停计时，以及锁车离开蓝牙范围静止 10 分钟通知提醒与末尾无效时长自动裁剪。
- **机电融合趋势图（Swift Charts）**：历史行程详情页支持切换回放「速度 / 输出功率 (W) / 电池总压 (V)」动态曲线，并可根据实测行程自动学习百公里电耗校准预估续航。

### 3. 桌面组件、锁屏组件与「离线推算」充电灵动岛
- **5 款桌面与锁屏小组件**：涵盖桌面小号、中号、大号（含各串电芯柱状图）及锁屏圆形电量环、锁屏矩形续航条；离车超过 15 分钟自动切换离线缓存标识。
- **充电倒计时灵动岛（Live Activities）**：在车棚插上充电器识别到正向电流后，结合待充安时缺口与磷酸铁锂末端恒压均衡缓冲时长推算预计充满时刻。锁车上楼断开蓝牙后自动转为「离线推算」继续倒计时，并触发本地定时充满通知。

### 4. 双源高可用室外天气（自动降级）
- **开箱免配置可用**：默认集成免密钥的 **Open-Meteo** 实时气象接口，克隆编译后无需申请任何 API Key 即可显示当地室外气温与天气状态。
- **可选和风天气 1km 实况源 + 故障自动回退**：支持在 App「设置」页填入个人和风天气 `API Host` 与 `API Key`（仅存于手机本地 `UserDefaults`）；若遇网络波动、配额受限或接口异常，自动无感降级回 Open-Meteo 备用源。

### 5. 全量本地备份与 GPX 导出
- 采用「轻量行程列表索引 + 按需加载单次轨迹分片」存储架构，支持一键导出/导入 `.json` 全量备份包（方便免费个人开发者证书每 7 天续签或换机时无损恢复数据）及单次行程 `.gpx` 轨迹分享。

---

## 硬件与协议兼容性说明

不同品牌与批次的两轮车锂电池保护板（BMS）所采用的蓝牙特征与串口帧结构存在差异，下表列出了当前内置解码器的适配范围：

| 项目 | 当前内置协议规格 (`YadiCalibratedDecoder`) | 备注说明 |
| :--- | :--- | :--- |
| **GATT 服务 UUID** | `6E400001-B5A3-F393-E0A9-E50E24DCCA9E` | Nordic UART 透传服务 (NUS) |
| **写入特征 (RX)** | `6E400002-B5A3-F393-E0A9-E50E24DCCA9E` | 支持 Write / Write Without Response |
| **通知特征 (TX)** | `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` | Notify ASCII-Hex 帧流 |
| **常见广播名称** | `FD*`、`亚迪*`、`BYD*` 等 | 搜索列表支持切换查看周围全部蓝牙外设 |
| **协议帧结构** | `YADI-F403`（ASCII Hex 编码 + Modbus CRC-16） | 分 3 块读取拼合 124 字节完整寄存器页，自适应 1~24 串电芯 |

> **如何适配其他 BMS 协议？**
> 本项目已将蓝牙扫描连接层（`BluetoothEngine.swift`）与字节流解码层（`FileBatteryShared.swift` 中的 `YadiCalibratedDecoder`）解耦。若您的电池采用小象（JBD）、极空（JK-BMS）、达锂（Daly）或其他私有串口协议，欢迎参考 `YadiCalibratedDecoder` 提交 PR 扩展新的协议解码器。

---
## 免 Xcode 手机直接下载安装 (.ipa)

如果您没有 Mac 电脑或不想配置 Xcode 编译环境，可直接下载本仓库自动构建的 `.ipa` 安装包自签安装：

- **最新版 `.ipa` 直接下载**：[点击下载 BYDBatteryMonitor.ipa](https://github.com/Bellill/BYDBatteryMonitor/releases/latest/download/BYDBatteryMonitor.ipa)

### 常见自签安装方式
1. **iPhone 本机安装与免电脑续签（SideStore）**：手机配置好 [SideStore](https://sidestore.io/) 后，在 iPhone Safari 点击上方链接下载 `BYDBatteryMonitor.ipa`，通过系统分享菜单导入 SideStore 即可用个人免费 Apple ID 完成签名安装（连 Wi-Fi 即可在手机内自动续期 7 天证书）。
2. **Windows / Mac 电脑辅助自签（Sideloadly / AltStore / 爱思助手）**：在电脑下载上方 `.ipa` 文件，手机连上数据线，使用 Sideloadly 的 Apple ID 签名功能一键装入手机。
3. **注意事项**：使用免费个人 Apple ID 自签 `.ipa` 时，签名工具通常会移除跨进程 `App Groups` 权限（或在弹窗询问时请选择保留主应用 / 移除小组件扩展）。应用已内置沙盒自动降级保护，主程序内的蓝牙 BMS 监控、骑行码表、轨迹记录与本地通知均可正常使用。

## 编译与真机安装指南

### 环境要求
- macOS + **Xcode 16.0 及以上**
- 真机系统：**iOS 17.0 及以上**（模拟器不支持调用硬件蓝牙，但可在「电池管家 -> 设备管理」中点击“注入实车样本数据”预览全部 UI 与桌面小组件）

### 快速上手步骤
1. **克隆仓库并用 Xcode 打开**
   ```bash
   git clone [https://github.com/](https://github.com/)<你的GitHub用户名>/BYDBatteryMonitor.git
   cd BYDBatteryMonitor
   open BYDBatteryMonitor.xcodeproj
   ```
2. **修改签名与 Bundle Identifier**
   - 在 Xcode 左侧点击顶部的 `BYDBatteryMonitor` 工程图标，在 `TARGETS` 下依次选中 `BYDBatteryMonitor` 和 `BYDBatteryWidgetExtension`：
   - 进入 **Signing & Capabilities**，将 **Team** 切换为你自己的 Apple ID（个人免费账号 `Personal Team` 或付费开发者账号均可）。
   - 将主程序的 **Bundle Identifier** 改为你的唯一标识（例如 `com.yourname.BYDBatteryMonitor`），将小组件的 Bundle Identifier 改为对应前缀加后缀（例如 `com.yourname.BYDBatteryMonitor.BYDBatteryWidget`）。
3. **关于 `App Groups` 跨进程共享的说明**
   - **付费开发者账号**：在主程序与小组件的 `Signing & Capabilities -> App Groups` 中新建并同时勾选你自己的 Group ID（如 `group.com.yourname.bydbattery`），同步替换 `FileBatteryShared.swift` 中 `SharedSnapshotStore.appGroupID` 的字符串即可启用桌面/锁屏小组件实时同步。
   - **免费个人账号 (`Personal Team`)**：若真机编译提示个人免费团队不支持 `App Groups`，可在两个 Target 的 `Signing & Capabilities` 中点垃圾桶移除 `App Groups` 后直接编译安装。代码内置了沙盒目录自动降级机制，主程序的蓝牙 BMS 监控、骑行码表、轨迹记录与本地通知均可正常运行（免费签名每 7 天到期后，连电脑按 `Cmd + R` 覆盖安装即可无损续期，建议定期在设置页导出 `.json` 备份）。
4. **首次连接注意事项**
   - 请勿在 iOS「系统设置 -> 蓝牙」列表中手动配对电池；
   - 连接前请先在微信后台彻底划掉可能占用单路蓝牙连接的原厂电池小程序，再打开本应用点击 **「搜索电池」** 选择设备。

---

## 工程结构概览

```text
BYDBatteryMonitor/
├── BYDBatteryMonitor/
│   ├── BYDBatteryMonitorApp.swift   # 应用入口与前后台生命周期 (scenePhase) 调度
│   ├── FileBatteryShared.swift      # 主程序与 Widget 共享模型、F403 解码器、火星坐标转换、App Group 存储
│   ├── BluetoothEngine.swift        # BLE 多车型扫描器、F403 分块会话、充电灵动岛与铁锂养护管理
│   ├── RidingEngine.swift           # GPS/气压计码表、智能启停、分片轨迹库、双源天气降级、GPX/JSON 备份
│   └── ContentView.swift            # 三栏主界面、蓝牙设备搜索面板、Swift Charts 机电曲线与设置自检页
└── BYDBatteryWidget/
    ├── BYDBatteryWidget.swift       # 桌面小/中/大号组件、锁屏组件、离线推算充电灵动岛视图
    └── BYDBatteryWidgetBundle.swift # WidgetBundle 注册入口
```

---

## 隐私与安全免责声明

- 本项目属于个人爱好者基于实车通信特征开发的开源学习与自用工具，与比亚迪股份有限公司、弗迪电池或车辆制造商无官方关联。
- 应用全程仅对 BMS 执行**只读查询指令**（`0x03` 读寄存器功能码），不写入或修改任何保护板硬件参数；全部骑行轨迹与电池快照均保存在用户手机本地沙盒中。
- 骑行期间请遵守道路交通安全法规，切勿在行驶中分心操作手机。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源，欢迎提交 Issue 与 Pull Request 共同完善更多两轮车 BMS 协议支持。
