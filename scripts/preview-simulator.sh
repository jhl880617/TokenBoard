#!/bin/bash
set -euo pipefail
SIM="${1:?用法: bash scripts/preview-simulator.sh <模拟器-UDID>}"
export npm_config_cache=/tmp/tokenboard-npm-cache
cleanup_serve_sim() {
  npx --yes serve-sim@latest --kill "$SIM" >/dev/null 2>&1 || true
}
trap cleanup_serve_sim EXIT INT TERM HUP
cleanup_serve_sim
npx --yes serve-sim@latest "$SIM"
