#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# Take the production date parser, without the unrelated SwiftUI chat types.
{ printf 'import Foundation\n'; sed -n '/^enum ClaudeDateParser {/,/^}/p' TokenBoard/Features/ClaudeReplica/ClaudeChatModels.swift; } > "$out/ClaudeDateParser.swift"
"${SWIFTC:-swiftc}" -swift-version 5 -O -parse-as-library "$out/ClaudeDateParser.swift" \
  TokenBoard/Features/Code/{CodeModels,T3ThreadDelta}.swift Tests/T3TimelinePerformanceChecks.swift -o "$out/timeline"
"$out/timeline" "$@"
