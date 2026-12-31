#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SANDBOX_DIR="/tmp/BYDBatteryMonitor_QARunner"
LOG_FILE="/tmp/BYDBatteryMonitor_QA_TestResult.log"

echo "============================================================"
echo " BYDBatteryMonitor V1.6 自动化 QA 验证流水线"
echo " 执行时间: $(date '+%Y-%m-%d %H:%M:%S')"
echo " Xcode版本: $(xcodebuild -version | tr '\n' ' ')"
echo " Swift版本: $(swift --version 2>&1 | head -n 1)"
echo "============================================================"

echo ""
echo "[1/4] 校验源码 Info.plist 语法与核心隐私权限键 (TC-BLD-01)..."
plutil -lint "$PROJECT_ROOT/BYDBatteryMonitor/Info.plist"
plutil -lint "$PROJECT_ROOT/BYDBatteryWidget/Info.plist"

REQUIRED_KEYS=(
  "NSBluetoothAlwaysUsageDescription"
  "NSLocationWhenInUseUsageDescription"
  "NSMotionUsageDescription"
  "NSSupportsLiveActivities"
  "UILaunchScreen"
)
for KEY in "${REQUIRED_KEYS[@]}"; do
  if ! /usr/libexec/PlistBuddy -c "Print :$KEY" "$PROJECT_ROOT/BYDBatteryMonitor/Info.plist" >/dev/null 2>&1; then
    echo "❌ FAIL: BYDBatteryMonitor/Info.plist 缺少关键键: $KEY"
    exit 1
  fi
  echo "  ✓ $KEY 已配置"
done

echo ""
echo "[2/4] 构建隔离测试沙盒 (保护原工程 Xcode 27 真机签名配置)..."
rm -rf "$SANDBOX_DIR"
mkdir -p "$SANDBOX_DIR"
rsync -a --exclude '.git' --exclude 'BYDBatteryMonitor.xcodeproj' --exclude 'build' \
  "$PROJECT_ROOT/" "$SANDBOX_DIR/"

cd "$SANDBOX_DIR"
xcodegen generate

echo ""
echo "[3/4] 验证 Release 无签名生产构建与产物 Info.plist 合并结果..."
xcodebuild \
  -project BYDBatteryMonitor.xcodeproj \
  -scheme BYDBatteryMonitor \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$SANDBOX_DIR/build_release" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build > "$SANDBOX_DIR/release_build.log" 2>&1 || {
    grep -E "(warning:|error:|\*\* BUILD)" "$SANDBOX_DIR/release_build.log" || tail -n 20 "$SANDBOX_DIR/release_build.log"
    exit 1
  }
grep -E "(warning:|error:|\*\* BUILD)" "$SANDBOX_DIR/release_build.log" || true

BUILT_PLIST="$SANDBOX_DIR/build_release/Build/Products/Release-iphoneos/BYDBatteryMonitor.app/Info.plist"
for KEY in "${REQUIRED_KEYS[@]}"; do
  if ! /usr/libexec/PlistBuddy -c "Print :$KEY" "$BUILT_PLIST" >/dev/null 2>&1; then
    echo "❌ FAIL: Release 编译产物 Info.plist 丢失键: $KEY"
    exit 1
  fi
done
echo "  ✓ Release 产物 Info.plist 全部权限、UILaunchScreen 与 Live Activity 键值核验通过！"

echo ""
echo "[4/4] 预热标准 iPhone 模拟器并执行全套 XCTest 单元测试..."
SIM_UDID=$(xcrun simctl list devices available -j | python3 -c '
import sys, json
data = json.load(sys.stdin)
candidates = []
for runtime, devs in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devs:
        name = d.get("name", "")
        if not d.get("isAvailable") or "iPhone" not in name:
            continue
        is_booted = 1 if d.get("state") == "Booted" else 0
        is_standard = 0 if ("Duo" in name or "Air" in name) else 1
        is_pro = 1 if "Pro" in name else 0
        candidates.append((is_booted, is_standard, is_pro, runtime, name, d["udid"]))
candidates.sort(reverse=True)
print(candidates[0][5] if candidates else "")
')

if [[ -z "$SIM_UDID" ]]; then
  echo "⚠️ 当前未安装可用 iPhone 模拟器，无法运行 Simulator XCTest (标记为 BLOCKED)"
  exit 2
fi

SIM_NAME=$(xcrun simctl list devices available | grep "$SIM_UDID" | head -n 1 | sed 's/^[[:space:]]*//')
echo "  → 目标模拟器: $SIM_NAME"
echo "  → 正在确保模拟器内核已就绪 (simctl bootstatus)..."
xcrun simctl boot "$SIM_UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$SIM_UDID" -b

set +e
xcodebuild test \
  -project BYDBatteryMonitor.xcodeproj \
  -scheme BYDBatteryMonitor \
  -destination "platform=iOS Simulator,id=$SIM_UDID" \
  -derivedDataPath "$SANDBOX_DIR/build_sim_test" \
  -only-testing:BYDBatteryMonitorTests \
  -parallel-testing-enabled NO \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  AD_HOC_CODE_SIGNING_ALLOWED=YES \
  PROVISIONING_PROFILE_SPECIFIER="" \
  DEVELOPMENT_TEAM="" \
  2>&1 | tee "$LOG_FILE" | grep -E "(Test Suite '.*' (started|passed|failed)|Test Case '.*' (passed|failed)|Executed [0-9]+ test|TEST SUCCEEDED|TEST FAILED|error:)"
TEST_EXIT=${PIPESTATUS[0]}
set -e

echo ""
echo "============================================================"
if [[ $TEST_EXIT -eq 0 ]]; then
  echo "✅ QA 自动化测试套件全部执行通过！完整日志: $LOG_FILE"
else
  echo "❌ QA 自动化测试存在失败项 (Exit $TEST_EXIT)，请检查日志: $LOG_FILE"
  tail -n 35 "$LOG_FILE" || true
  exit $TEST_EXIT
fi
