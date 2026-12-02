#!/bin/bash
# build-swift.sh: Cpu0 対応の Swift コンパイラと Embedded Swift 標準ライブラリを
# ビルドする。先に scripts/build-llvm.sh を済ませておくこと。
#
#   scripts/build-swift.sh             コンパイラ + 標準ライブラリ (初回 30 分前後)
#   scripts/build-swift.sh compiler    コンパイラ (swift-frontend) だけ
#   scripts/build-swift.sh stdlib      Embedded Swift 標準ライブラリだけ
#
# Swift 公式の utils/build-script は使わず、cmake を直接呼んでいる。
# build-script は LLVM も含めて全部を自分でビルドし直すため、
# 「自分でビルドした LLVM を使い、必要な部分だけビルドする」には向かない。
set -euo pipefail
source "$(dirname "$0")/env.sh"

SRC="$CPU0_ROOT/swift-project"
LLVM_BUILD="$CPU0_ROOT/build/llvm"
CMARK_BUILD="$CPU0_ROOT/build/cmark"
SWIFT_BUILD="$CPU0_ROOT/build/swift"

# ホスト (macOS) 用のコンパイラ。Swift コンパイラ自身の一部は Swift で
# 書かれているので、ビルドにはインストール済みの Swift ツールチェーンが要る。
TOOLCHAIN_BIN="$(dirname "$(xcrun -f swiftc)")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
DEPLOYMENT_TARGET=13.0

common_flags=(
  -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER="$TOOLCHAIN_BIN/clang"
  -DCMAKE_CXX_COMPILER="$TOOLCHAIN_BIN/clang++"
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
  -DCMAKE_OSX_SYSROOT="$SDK"
  -DCMAKE_OSX_ARCHITECTURES=arm64
)

# --- 1. cmark (Swift コンパイラが依存する Markdown パーサ) --------------------
if [[ ! -f "$CMARK_BUILD/build.ninja" ]]; then
  cmake "${common_flags[@]}" -S "$SRC/cmark" -B "$CMARK_BUILD" -DCMARK_THREADING=ON
fi
ninja -C "$CMARK_BUILD"

# --- 2. Swift の構成 -----------------------------------------------------------
if [[ ! -f "$SWIFT_BUILD/build.ninja" ]]; then
  swift_flags=(
    -DCMAKE_Swift_COMPILER="$TOOLCHAIN_BIN/swiftc"
    -DCMAKE_LIBTOOL="$TOOLCHAIN_BIN/libtool"
    -DLLVM_ENABLE_ASSERTIONS=TRUE

    # ホストの設定
    -DSWIFT_HOST_TRIPLE="arm64-apple-macosx$DEPLOYMENT_TARGET"
    -DSWIFT_HOST_VARIANT=macosx
    -DSWIFT_HOST_VARIANT_SDK=OSX
    -DSWIFT_HOST_VARIANT_ARCH=arm64
    -DSWIFT_SDKS=OSX
    -DSWIFT_DARWIN_SUPPORTED_ARCHS=arm64
    -DSWIFT_DARWIN_DEPLOYMENT_VERSION_OSX="$DEPLOYMENT_TARGET"
    -DSWIFT_DARWIN_XCRUN_TOOLCHAIN=default
    -DSWIFT_LIPO="$TOOLCHAIN_BIN/lipo"

    # コンパイラのうち Swift で書かれた部分は、ホストのツールチェーンで
    # コンパイルする (自分自身でコンパイルし直す「ブートストラップ」はしない)
    -DBOOTSTRAPPING_MODE=HOSTTOOLS

    # ★ 自分でビルドした Cpu0 入りの LLVM / clang を使う
    -DLLVM_DIR="$LLVM_BUILD/lib/cmake/llvm"
    -DClang_DIR="$LLVM_BUILD/lib/cmake/clang"
    -DSWIFT_NATIVE_LLVM_TOOLS_PATH="$LLVM_BUILD/bin"
    -DSWIFT_NATIVE_CLANG_TOOLS_PATH="$LLVM_BUILD/bin"
    -DLLVM_VERSION_MAJOR:STRING=21 -DLLVM_VERSION_MINOR:STRING=0 -DLLVM_VERSION_PATCH:STRING=0
    -DCLANG_VERSION_MAJOR:STRING=21 -DCLANG_VERSION_MINOR:STRING=0 -DCLANG_VERSION_PATCH:STRING=0

    # 依存するソース
    -DSWIFT_PATH_TO_CMARK_SOURCE="$SRC/cmark"
    -DSWIFT_PATH_TO_CMARK_BUILD="$CMARK_BUILD"
    -DSWIFT_BUILD_SWIFT_SYNTAX=TRUE
    -DSWIFT_PATH_TO_SWIFT_SYNTAX_SOURCE="$SRC/swift-syntax"
    -DSWIFT_BUILD_REGEX_PARSER_IN_COMPILER=TRUE
    -DSWIFT_PATH_TO_STRING_PROCESSING_SOURCE="$SRC/swift-experimental-string-processing"

    # 使わないものは無効にする
    -DSWIFT_INCLUDE_TESTS=FALSE
    -DSWIFT_INCLUDE_DOCS=FALSE
    -DSWIFT_BUILD_EXAMPLES=FALSE
    -DSWIFT_BUILD_REMOTE_MIRROR=FALSE
    -DSWIFT_BUILD_LIBEXEC=FALSE
    -DSWIFT_BUILD_SOURCEKIT=FALSE
    -DSWIFT_BUILD_PERF_TESTSUITE=FALSE
    -DSWIFT_BUILD_CLANG_OVERLAYS=FALSE
    -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=FALSE
    -DSWIFT_BUILD_STATIC_SDK_OVERLAY=FALSE
    -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=FALSE
    -DSWIFT_IMPLICIT_CONCURRENCY_IMPORT=FALSE
    -DSWIFT_ENABLE_EXPERIMENTAL_DIFFERENTIABLE_PROGRAMMING=FALSE
    -DSWIFT_ENABLE_EXPERIMENTAL_DISTRIBUTED=FALSE
    -DSWIFT_ENABLE_EXPERIMENTAL_OBSERVATION=FALSE
    -DSWIFT_ENABLE_EXPERIMENTAL_STRING_PROCESSING=FALSE
    -DSWIFT_ENABLE_SYNCHRONIZATION=FALSE
    -DSWIFT_ENABLE_RUNTIME_MODULE=FALSE
    -DSWIFT_ENABLE_BACKTRACING=FALSE
    -DSWIFT_ENABLE_DISPATCH=FALSE
    -DSWIFT_ENABLE_VOLATILE=TRUE

    # 標準ライブラリのビルド定義 (stdlib/) を読み込ませるために TRUE にする。
    # macOS 用の標準ライブラリを実際にビルドするわけではない
    # (下で必要なターゲットだけを ninja に指定する)。
    -DSWIFT_BUILD_DYNAMIC_STDLIB=TRUE
    -DSWIFT_BUILD_STATIC_STDLIB=FALSE
    -DSWIFT_STDLIB_ASSERTIONS=TRUE
    -DSWIFT_STDLIB_BUILD_TYPE=Release

    # ★ Embedded Swift 標準ライブラリを Cpu0 向けにだけビルドする
    -DSWIFT_SHOULD_BUILD_EMBEDDED_STDLIB=TRUE
    -DSWIFT_SHOULD_BUILD_EMBEDDED_STDLIB_CROSS_COMPILING=TRUE
    -DSWIFT_EMBEDDED_STDLIB_EXTRA_TARGET_TRIPLES=cpu0el-none-none-elf
    -DSWIFT_EMBEDDED_STDLIB_BUILD_EXTRA_TARGET_TRIPLES_ONLY=TRUE

    -DPKG_CONFIG_EXECUTABLE=/usr/bin/false
  )
  cmake "${common_flags[@]}" "${swift_flags[@]}" -S "$SRC/swift" -B "$SWIFT_BUILD"
fi

# --- 3. ビルド -----------------------------------------------------------------
what="${1:-all}"

if [[ "$what" == all || "$what" == compiler ]]; then
  # コンパイラ本体。swiftc は swift-frontend へのシンボリックリンクになる。
  ninja -C "$SWIFT_BUILD" swift-frontend
fi

if [[ "$what" == all || "$what" == stdlib ]]; then
  # embedded-stdlib   : Swift.swiftmodule (標準ライブラリ本体)
  # embedded-unicode  : libswiftUnicodeDataTables.a (文字列処理用のデータ)
  # embedded-volatile : _Volatile.swiftmodule (メモリマップド I/O 用)
  ninja -C "$SWIFT_BUILD" embedded-stdlib embedded-unicode embedded-volatile
fi
