#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
code=TokenBoard/Features/Code
"${SWIFTC:-swiftc}" -swift-version 5 -parse-as-library \
  "$code"/{CodeModels,T3Client,T3MessageSubmission,T3ThreadDelta,T3WorkspaceFile,T3RuntimeReply,T3ScheduledTaskEdit,T3WorkingTreeRefresh,T3ShellWire}.swift \
  Tests/T3TransportChecks.swift -o "$out/transport"
if [[ "$(uname -s)" == Darwin ]]; then
  "${SWIFTC:-swiftc}" -swift-version 5 -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library \
    TokenBoard/Core/DashboardSnapshot.swift "$code"/{CodeModels,T3Mapping,T3ScheduledTaskEdit}.swift \
    Tests/T3ModelPreferencesChecks.swift -o "$out/model-preferences"
  "$out/model-preferences"
  bash scripts/check-t3-disk-cache.sh
  bash scripts/check-t3-visibility.sh
fi
"$out/transport"
TZ=Asia/Shanghai PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests -p 'test_*.py'
git diff --check
