#!/bin/bash
# build-runtime.sh: crt0.o / libc.a / libbuiltins.a をビルドする。
#
#   scripts/build-runtime.sh          変更されたものだけビルド
#   scripts/build-runtime.sh clean    全て作り直す (コンパイラを変更した後など)
set -euo pipefail
source "$(dirname "$0")/env.sh"

if [[ "${1:-}" == clean ]]; then
  rm -rf "$CPU0_RUNTIME"
fi

make -C "$CPU0_ROOT/runtime" -j8 TARGET="$CPU0_TARGET" OUT="$CPU0_RUNTIME"
