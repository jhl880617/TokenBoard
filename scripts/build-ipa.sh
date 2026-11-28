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

BUILD_DIR="$ROOT/dist"
ARCHIVE="$BUILD_DIR/TokenBoard.xcarchive"
OUT="$BUILD_DIR/TokenBoard-${VERSION}-unsigned.ipa"

rm -rf "$ARCHIVE" "$BUILD_DIR/Payload" "$OUT"
mkdir -p "$BUILD_DIR"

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
if [ ! -d "$APP/PlugIns/TokenBoardWidget.appex" ]; then
  echo "警告：缺少 TokenBoardWidget.appex，小组件不会随包安装" >&2
fi

echo "==> 打包 Payload"
mkdir -p "$BUILD_DIR/Payload"
cp -R "$APP" "$BUILD_DIR/Payload/"
( cd "$BUILD_DIR" && zip -qry "$OUT" Payload && rm -rf Payload )

echo "==> 完成"
echo "IPA:    $OUT"
echo "大小:   $(du -h "$OUT" | cut -f1)"
echo "SHA256: $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
