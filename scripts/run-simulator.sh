#!/bin/bash
set -euo pipefail
SIMULATOR_ID="${1:?用法: bash scripts/run-simulator.sh <模拟器-UDID>}"
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_ROOT=/tmp/tokenboard-build
BUILD_LOG=/tmp/tokenboard-build.log
SIM_STATE="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; u=sys.argv[1]; print(next((d["state"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["udid"]==u),"Missing"))' "$SIMULATOR_ID")"
if [[ "$SIM_STATE" == Missing ]]; then
  echo "找不到指定的可用模拟器。" >&2
  exit 1
fi
if [[ "$SIM_STATE" != Booted ]]; then
  xcrun simctl boot "$SIMULATOR_ID"
  xcrun simctl bootstatus "$SIMULATOR_ID" -b
fi
if ! xcodebuild -project "$PROJECT_ROOT/TokenBoard.xcodeproj" -scheme TokenBoard \
  -configuration Debug -sdk iphonesimulator \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$BUILD_ROOT" CODE_SIGNING_ALLOWED=NO build > "$BUILD_LOG" 2>&1; then
  tail -60 "$BUILD_LOG" >&2
  exit 1
fi
xcrun simctl install "$SIMULATOR_ID" "$BUILD_ROOT/Build/Products/Debug-iphonesimulator/TokenBoard.app"
xcrun simctl launch "$SIMULATOR_ID" local.tokenboard.preview
echo "TokenBoard 已在模拟器运行。"
