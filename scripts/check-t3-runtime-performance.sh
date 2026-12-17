#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
{ printf 'import Foundation\n'; sed -n '/^enum ClaudeDateParser {/,/^}/p' TokenBoard/Features/ClaudeReplica/ClaudeChatModels.swift; } > "$out/ClaudeDateParser.swift"
"${SWIFTC:-swiftc}" -swift-version 5 -O -parse-as-library "$out/ClaudeDateParser.swift" \
  TokenBoard/Features/Code/{CodeModels,T3RuntimeReply}.swift Tests/T3RuntimeIndexPerformanceChecks.swift -o "$out/runtime"
"$out/runtime"
