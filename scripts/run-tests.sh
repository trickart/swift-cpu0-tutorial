#!/bin/bash
# run-tests.sh: 一通りのテストを実行する。
#
#   1. LLVM の回帰テスト (llvm/test/CodeGen/Cpu0, llvm/test/MC/Cpu0)
#   2. シミュレータの単体テスト
#   3. C のサンプル     (-O0 / -O2)
#   4. Swift のサンプル (-Onone / -O / -Osize)、Swift と C の相互呼び出し
#
# 3 と 4 は、同じ実行ファイルを
#   * cpu0sim (自作シミュレータ)
#   * オリジナルの Verilog 実装 (iverilog がある場合)
# の両方で実行し、テストが成功することと、両者の出力が一致することを確認する。
set -uo pipefail
source "$(dirname "$0")/env.sh"
cd "$CPU0_ROOT"

SIM="$CPU0_SIM"
OUT="$CPU0_ROOT/build/tests"
mkdir -p "$OUT"
failed=0

have_verilog=0
command -v iverilog > /dev/null && have_verilog=1

run() {  # run <表示名> <コマンド...>
  local name="$1"; shift
  if "$@" > "$OUT/last.log" 2>&1; then
    echo "PASS  $name"
  else
    echo "FAIL  $name   (ログ: $OUT/failed-$failed.log)"
    cp "$OUT/last.log" "$OUT/failed-$failed.log"
    failed=$((failed + 1))
  fi
}

# 実行ファイルを cpu0sim と Verilog の両方で実行する
run_both() {  # run_both <表示名> <実行ファイル>
  local name="$1" exe="$2"
  run "$name [cpu0sim]" bash -c "'$SIM' '$exe' > '$exe.sim.txt'; rc=\$?; cat '$exe.sim.txt'; exit \$rc"
  if [[ $have_verilog -eq 1 ]]; then
    # Verilog 実装は終了コードを返せないので、出力が cpu0sim と一致するかで判定する
    run "$name [verilog]" bash -c \
      "scripts/cpu0-verilog -q '$exe' > '$exe.verilog.txt' && diff '$exe.sim.txt' '$exe.verilog.txt'"
  fi
}

echo "== LLVM 回帰テスト"
run "llvm-lit CodeGen/Cpu0 MC/Cpu0" \
  "$CPU0_LLVM_BIN/llvm-lit" \
  swift-project/llvm-project/llvm/test/CodeGen/Cpu0 \
  swift-project/llvm-project/llvm/test/MC/Cpu0

echo "== シミュレータの単体テスト"
run "swift test (sim)" swift test --package-path sim

echo "== C"
for opt in -O0 -O2; do
  exe="$OUT/c-test$opt.elf"
  run "examples/c/test.c $opt (ビルド)" scripts/cpu0-cc $opt -o "$exe" examples/c/test.c
  run_both "examples/c/test.c $opt" "$exe"
done

if [[ -x "$CPU0_SWIFT_BIN/swiftc" ]]; then
  echo "== Swift"
  for opt in -Onone -O -Osize; do
    exe="$OUT/swift-test$opt.elf"
    run "examples/swift/test.swift $opt (ビルド)" \
      scripts/cpu0-swiftc $opt -o "$exe" examples/swift/test.swift
    run_both "examples/swift/test.swift $opt" "$exe"
  done

  exe="$OUT/swift-interop.elf"
  run "examples/swift/interop (ビルド)" bash -c \
    "'$CPU0_LLVM_BIN/clang' --target=$CPU0_TARGET -ffreestanding -O2 -isystem runtime/include \
       -c examples/swift/interop/support.c -o '$OUT/support.o' && \
     scripts/cpu0-swiftc -import-bridging-header examples/swift/interop/bridge.h \
       -o '$exe' examples/swift/interop/main.swift '$OUT/support.o'"
  run_both "examples/swift/interop" "$exe"
fi

echo
[[ $have_verilog -eq 0 ]] && echo "(iverilog が無いので Verilog 実装での実行は省略しました)"
if [[ $failed -eq 0 ]]; then
  echo "全てのテストに成功しました"
else
  echo "$failed 件のテストが失敗しました"
  exit 1
fi
