#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# Match the date parsing and cache size used by the shipped app, not a test formatter.
{ printf 'import Foundation\n'; sed -n '/^enum ClaudeDateParser {/,/^}/p' TokenBoard/Features/ClaudeReplica/ClaudeChatModels.swift; } > "$out/ClaudeDateParser.swift"
"${SWIFTC:-swiftc}" -swift-version 5 -O -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library \
  "$out/ClaudeDateParser.swift" TokenBoard/Core/DashboardSnapshot.swift \
  TokenBoard/Features/Code/{CodeModels,T3Mapping,T3ScheduledTaskEdit}.swift \
  Tests/T3ShellPerformanceChecks.swift -o "$out/shell"
"$out/shell" "$@"
