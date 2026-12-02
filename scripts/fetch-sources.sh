#!/bin/bash
# fetch-sources.sh: Swift 6.4.2 とそれに対応する LLVM のソースを取得し、
# patches/ の Cpu0 対応パッチを適用する。オリジナルの Cpu0 チュートリアル
# (ref/lbd。Verilog 実装を含む) も取得する。
#
# swift-project/ が既にある場合は何もしない (手元の変更を壊さないため)。
set -euo pipefail
source "$(dirname "$0")/env.sh"

TAG=swift-6.4.2-RELEASE
DEST="$CPU0_ROOT/swift-project"

# オリジナルの Cpu0 チュートリアル (lbd)。Verilog 実装 cpu0.v を未改変のまま使う。
# 動作確認したコミットに固定して取得する。
LBD_COMMIT=2dcc814952a98716bf4916e019af35f39d1be8c9
LBD="$CPU0_ROOT/ref/lbd"
if [[ ! -d "$LBD" ]]; then
  mkdir -p "$LBD"
  git -C "$LBD" init -q
  git -C "$LBD" remote add origin https://github.com/Jonathan2251/lbd.git
  git -C "$LBD" fetch -q --depth 1 origin "$LBD_COMMIT"
  git -C "$LBD" checkout -q FETCH_HEAD
  echo "ref/lbd を取得しました。"
fi

if [[ -d "$DEST/llvm-project" ]]; then
  echo "swift-project/ は既に存在します。何もしません。"
  exit 0
fi

mkdir -p "$DEST"
cd "$DEST"

# 履歴は不要なので --depth 1 で取得する
clone() { git clone --depth 1 --branch "$TAG" "https://github.com/swiftlang/$1.git" "$2"; }
clone llvm-project llvm-project   # LLVM / clang / lld (Swift 用のフォーク)
clone swift        swift          # Swift コンパイラと標準ライブラリ
clone swift-cmark  cmark          # Swift コンパイラが依存する Markdown パーサ
clone swift-syntax swift-syntax   # Swift コンパイラが依存する構文解析ライブラリ
# Swift コンパイラに組み込まれる正規表現リテラルのパーサ
clone swift-experimental-string-processing swift-experimental-string-processing

# Cpu0 対応を適用する
git -C llvm-project apply --whitespace=nowarn "$CPU0_ROOT/patches/llvm-project.patch"
git -C swift        apply --whitespace=nowarn "$CPU0_ROOT/patches/swift.patch"
echo "ソースの取得とパッチの適用が終わりました。"
