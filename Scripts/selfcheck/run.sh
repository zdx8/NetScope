#!/bin/bash
# NetScope 无界面自检：只编译纯逻辑层 + 一个 main.swift，绕开 GUI 与 AppKit。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/netscope-selfcheck.XXXXXX")"
trap 'rm -rf "$OUT_DIR"' EXIT
OUT="$OUT_DIR/netscope-selfcheck"

swiftc -O -lsqlite3 -o "$OUT" \
  Sources/NetScope/Core/ProcCounters.swift \
  Sources/NetScope/Core/TrafficAggregator.swift \
  Sources/NetScope/Core/NettopPTY.swift \
  Sources/NetScope/Core/PhysicalInterfaceProbe.swift \
  Sources/NetScope/Core/TunnelDetector.swift \
  Sources/NetScope/Core/HistoryStore.swift \
  Sources/NetScope/Core/TrafficRange.swift \
  Sources/NetScope/Core/AlertCenter.swift \
  Sources/NetScope/Core/SystemLoadProbe.swift \
  Sources/NetScope/Core/ProcessLoadProbe.swift \
  Sources/NetScope/Core/SystemStatsProbe.swift \
  Sources/NetScope/Core/ProcessMetric.swift \
  Sources/NetScope/Support/Formatting.swift \
  Sources/NetScope/Support/MenuBarBadge.swift \
  Sources/NetScope/Support/MenuBarSparkline.swift \
  Scripts/selfcheck/main.swift

"$OUT"
