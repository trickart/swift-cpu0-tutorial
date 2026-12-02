# Cpu0 用ランタイムのビルド
#
#   make            build/runtime/ 以下に crt0.o, libc.a, libbuiltins.a を作る
#   make clean
#
# 生成物:
#   crt0.o          スタートアップコード (_start)
#   libc.a          最小限の C ライブラリ (libc.c)
#   libbuiltins.a   compiler-rt の builtins。64 ビット演算や浮動小数点演算など、
#                   Cpu0 の命令では直接実行できない演算を LLVM が関数呼び出し
#                   (__divdi3, __adddf3 など) に変換するので、その実体。

ROOT        := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
LLVM_BIN    ?= $(ROOT)/build/llvm/bin
COMPILER_RT ?= $(ROOT)/swift-project/llvm-project/compiler-rt/lib/builtins
OUT         ?= $(ROOT)/build/runtime
TARGET      ?= cpu0el-none-none-elf

CC := $(LLVM_BIN)/clang
AR := $(LLVM_BIN)/llvm-ar

CFLAGS := --target=$(TARGET) -ffreestanding -O2 -Wall \
          -isystem $(ROOT)/runtime/include

# compiler-rt から使うファイル。OS に依存するもの (atomic, emutls など) や
# 128 ビット整数用のものは除いてある。
BUILTINS_INT := absvdi2 absvsi2 addvdi3 addvsi3 ashldi3 ashrdi3 bswapdi2 \
  bswapsi2 clzdi2 clzsi2 cmpdi2 ctzdi2 ctzsi2 divdi3 divmoddi4 divmodsi4 \
  divsi3 ffsdi2 ffssi2 int_util lshrdi3 moddi3 modsi3 muldi3 mulodi4 mulosi4 \
  mulvdi3 mulvsi3 negdi2 negvdi2 negvsi2 paritydi2 paritysi2 popcountdi2 \
  popcountsi2 subvdi3 subvsi3 ucmpdi2 udivdi3 udivmoddi4 udivmodsi4 udivsi3 \
  umoddi3 umodsi3
BUILTINS_FP := adddf3 addsf3 comparedf2 comparesf2 divdf3 divsf3 extendsfdf2 \
  fixdfdi fixdfsi fixsfdi fixsfsi fixunsdfdi fixunsdfsi fixunssfdi fixunssfsi \
  floatdidf floatdisf floatsidf floatsisf floatundidf floatundisf floatunsidf \
  floatunsisf fp_mode muldf3 mulsf3 negdf2 negsf2 powidf2 powisf2 subdf3 \
  subsf3 truncdfsf2

BUILTINS_OBJS := $(patsubst %,$(OUT)/builtins/%.o,$(BUILTINS_INT) $(BUILTINS_FP))

all: $(OUT)/crt0.o $(OUT)/libc.a $(OUT)/libbuiltins.a

$(OUT)/crt0.o: crt0.S | $(OUT)
	$(CC) --target=$(TARGET) -c $< -o $@

# -fno-builtin: memcpy などの実装ループが memcpy 呼び出しに最適化されて
# 無限再帰になるのを防ぐ
$(OUT)/libc.o: libc.c | $(OUT)
	$(CC) $(CFLAGS) -fno-builtin -c $< -o $@

$(OUT)/libc.a: $(OUT)/libc.o
	rm -f $@ && $(AR) rcs $@ $^

$(OUT)/builtins/%.o: $(COMPILER_RT)/%.c | $(OUT)/builtins
	$(CC) $(CFLAGS) -fno-builtin -Wno-unused -c $< -o $@

$(OUT)/libbuiltins.a: $(BUILTINS_OBJS)
	rm -f $@ && $(AR) rcs $@ $^

$(OUT) $(OUT)/builtins:
	mkdir -p $@

clean:
	rm -rf $(OUT)

.PHONY: all clean
