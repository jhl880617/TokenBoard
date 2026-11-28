#!/bin/bash
# 一条命令发版：构建未签名 IPA → push 当前分支 → 打 tag → 建 GitHub Release 并挂上 IPA。
#
# 用法：bash scripts/release.sh v1.0.0
# 要求：工作区干净、已登录 gh（gh auth status）；IPA 不进 git 历史，只作为 Release 附件。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TAG="${1:-}"
if ! [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法：bash scripts/release.sh v1.0.0" >&2
  exit 1
fi

if [ -n "$(git status --porcelain)" ]; then
  echo "错误：工作区不干净，请先提交或 stash。" >&2
  exit 1
fi

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [ "$BRANCH" != "main" ]; then
  echo "警告：当前分支是 $BRANCH，不是 main。" >&2
fi

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  echo "错误：tag $TAG 已存在，换一个版本号。" >&2
  exit 1
fi

bash scripts/build-ipa.sh
IPA="$(ls -t dist/TokenBoard-*-unsigned.ipa | head -1)"
[ -f "$IPA" ] || { echo "错误：没有生成 IPA" >&2; exit 1; }

echo "==> 推送 $BRANCH"
git push origin "$BRANCH"

echo "==> 打 tag 并推送"
git tag -a "$TAG" -m "$TAG"
git push origin "$TAG"

NOTES="$(mktemp)"
trap 'rm -f "$NOTES"' EXIT
cat > "$NOTES" <<EOF
未签名 IPA，供用自己的 Apple ID 自签安装（Sideloadly / Esign / AltStore 等）。

- 附件：\`$(basename "$IPA")\`
- SHA256：\`$(shasum -a 256 "$IPA" | cut -d' ' -f1)\`
- 系统要求：iOS 26.0 及以上（工程 deployment target 为 26.0）
- 小组件：**本 IPA 没有小组件**——重签后共享钥匙串 / App Group entitlement 必然失效，小组件停在离线占位，主 App 不受影响；需要小组件请 clone 后用自己的 Team 编译
- 保真方式：clone 仓库，用自己的 Team 编译（见 README「构建与验证」）
EOF

if gh release view "$TAG" >/dev/null 2>&1; then
  echo "==> Release 已存在，覆盖附件"
  gh release upload "$TAG" "$IPA" --clobber
else
  echo "==> 创建 Release $TAG"
  gh release create "$TAG" "$IPA" --title "$TAG" --notes-file "$NOTES"
fi

echo "==> 完成：$(gh release view "$TAG" --json url -q .url)"
