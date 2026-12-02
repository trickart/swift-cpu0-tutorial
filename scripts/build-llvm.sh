#!/bin/bash
# build-llvm.sh: Cpu0 バックエンド入りの LLVM / clang / lld をビルドする。
#
#   scripts/build-llvm.sh              全体をビルド (初回は 20〜30 分)
#   scripts/build-llvm.sh llc          指定したターゲットだけビルド
#
# バックエンドを書き換えながら試すときは "llc" や "llvm-mc" だけを
# ビルドすると数十秒で済む。
set -euo pipefail
source "$(dirname "$0")/env.sh"

BUILD="$CPU0_ROOT/build/llvm"
mkdir -p "$BUILD"

if [[ ! -f "$BUILD/build.ninja" ]]; then
  cmake -G Ninja -S "$CPU0_ROOT/swift-project/llvm-project/llvm" -B "$BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DCMAKE_C_COMPILER="$(xcrun -f clang)" \
    -DCMAKE_CXX_COMPILER="$(xcrun -f clang++)" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="AArch64" \
    -DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD="Cpu0" \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DCLANG_INCLUDE_TESTS=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_ZSTD=OFF
fi

# 補足:
#  * LLVM_TARGETS_TO_BUILD=AArch64 はホスト (Apple Silicon) 用。Swift
#    コンパイラ自身のビルドに必要。Intel Mac なら X86 にする。
#  * Cpu0 は「実験的ターゲット」として追加する。llvm/CMakeLists.txt の
#    LLVM_ALL_EXPERIMENTAL_TARGETS に名前を足してある。
#  * LLVM_ENABLE_ASSERTIONS=ON は必須級。バックエンドの間違いの多くは
#    assert で早期に見つかる。

ninja -C "$BUILD" "$@"
