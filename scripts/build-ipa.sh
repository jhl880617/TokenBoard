#!/bin/bash
# 构建「未签名 IPA」，供他人用自己的 Apple ID 自签安装（Sideloadly / Esign / AltStore 等）。
#
# 产物：dist/TokenBoard-<版本>-unsigned.ipa（dist/ 已在 .gitignore 中，不会误提交）
# 说明：不做任何签名，所以不含 provisioning profile 与构建者证书；
#       小组件依赖的 App Group / 共享钥匙串 entitlement 在他人重签后通常会失效，
#       表现为「主 App 正常、小组件显示离线」。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SCHEME="TokenBoard"
# 分发用中性 bundle id；本机自己的构建可用 TOKENBOARD_BUNDLE_ID 覆盖
VERSION="$(grep -m1 -o 'MARKETING_VERSION = [0-9.]*;' TokenBoard.xcodeproj/project.pbxproj \
  | head -1 | sed -e 's/MARKETING_VERSION = //' -e 's/;//')"
VERSION="${VERSION:-1.0}"

BUILD_DIR="${TOKENBOARD_BUILD_DIR:-$ROOT/dist}"
ARCHIVE="$BUILD_DIR/TokenBoard.xcarchive"
OUT="$BUILD_DIR/TokenBoard-${VERSION}-unsigned.ipa"

mkdir -p "$BUILD_DIR"
if [ -e "$ARCHIVE" ] || [ -e "$OUT" ]; then
  BUILD_DIR="$(mktemp -d "$BUILD_DIR/build.XXXXXX")"
  ARCHIVE="$BUILD_DIR/TokenBoard.xcarchive"
  OUT="$BUILD_DIR/TokenBoard-${VERSION}-unsigned.ipa"
fi

echo "==> 归档（Release，无签名）"
xcodebuild \
  -project TokenBoard.xcodeproj \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  TOKENBOARD_BUNDLE_ID="${TOKENBOARD_BUNDLE_ID:-com.tokenboard.app}" \
  archive

APP="$ARCHIVE/Products/Applications/TokenBoard.app"
if [ ! -d "$APP" ]; then
  echo "错误：归档里没有 TokenBoard.app" >&2
  exit 1
fi
WIDGET="$APP/PlugIns/TokenBoardWidget.appex"
if [ ! -x "$WIDGET/TokenBoardWidget" ] ||
   [ "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$WIDGET/Info.plist")" != "com.apple.widgetkit-extension" ] ||
   [ "$(plutil -extract CFBundleIdentifier raw "$WIDGET/Info.plist")" != "${TOKENBOARD_BUNDLE_ID:-com.tokenboard.app}.widget" ]; then
  echo "错误：小组件缺失或注册信息异常，停止打包" >&2
  exit 1
fi

echo "==> 打包 Payload"
python3 - "$APP" "$OUT" <<'PACK'
import pathlib, subprocess, sys, tempfile
app, output = map(pathlib.Path, sys.argv[1:])
with tempfile.TemporaryDirectory(dir="/tmp") as stage:
    payload = pathlib.Path(stage) / "Payload"
    payload.mkdir()
    subprocess.run(["cp", "-R", app.resolve(), payload], check=True)
    subprocess.run(["zip", "-qry", output.resolve(), "Payload"], cwd=stage, check=True)
PACK
unzip -tq "$OUT" Payload/TokenBoard.app/PlugIns/TokenBoardWidget.appex/TokenBoardWidget

echo "==> 完成"
echo "IPA:    $OUT"
echo "大小:   $(du -h "$OUT" | cut -f1)"
echo "SHA256: $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
