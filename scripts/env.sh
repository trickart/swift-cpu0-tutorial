# 各スクリプトから source される共通設定。
# ビルド生成物の場所などは環境変数で上書きできる。

CPU0_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ターゲットトリプル。Cpu0 のリトルエンディアン版 (オリジナルの Cpu0 には
# ビッグエンディアンの cpu0 もあるが、このプロジェクトは cpu0el だけを扱う)
CPU0_TARGET=cpu0el-none-none-elf

# 自前ビルドした LLVM / Swift / ランタイムの場所
: "${CPU0_LLVM_BIN:=$CPU0_ROOT/build/llvm/bin}"
: "${CPU0_SWIFT_BIN:=$CPU0_ROOT/build/swift/bin}"
: "${CPU0_RUNTIME:=$CPU0_ROOT/build/runtime}"
: "${CPU0_SIM:=$CPU0_ROOT/sim/.build/release/cpu0sim}"

# オリジナルの Verilog 実装 (未改変のまま使う)
: "${CPU0_VERILOG_SRC:=$CPU0_ROOT/ref/lbd/lbdex/verilog/cpu0.v}"
