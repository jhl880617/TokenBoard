#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
code=TokenBoard/Features/Code
"${SWIFTC:-swiftc}" -swift-version 5 -parse-as-library \
  "$code"/{CodeModels,T3Client,T3MessageSubmission,T3ThreadDelta,T3WorkspaceFile}.swift \
  Tests/T3TransportChecks.swift -o "$out/transport"
"$out/transport"
TZ=Asia/Shanghai PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests -p 'test_*.py'
git diff --check
