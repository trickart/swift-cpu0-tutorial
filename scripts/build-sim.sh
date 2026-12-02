#!/bin/bash
# build-sim.sh: シミュレータ (cpu0sim) をビルドする。
# 生成物: sim/.build/release/cpu0sim
set -euo pipefail
source "$(dirname "$0")/env.sh"

swift build -c release --package-path "$CPU0_ROOT/sim"
