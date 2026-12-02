/* cpu0.h - Cpu0 のメモリマップド I/O */
#ifndef CPU0_H
#define CPU0_H

/* 文字出力。1 バイト書き込む (sb 命令) とその文字が出力される。
 * Verilog 実装 (cpu0.v) と cpu0sim の両方で使える。 */
#define CPU0_IO_PUTCHAR (*(volatile unsigned char *)0xff000000u)

/* 以下は cpu0sim 独自の拡張。Verilog 実装では書き込みは無視され、
 * 読み出しは不定値になる。 */
#define CPU0_IO_EXIT    (*(volatile unsigned int *)0xff000004u)  /* 終了コードを書くと終了 */
#define CPU0_IO_GETCHAR (*(volatile unsigned int *)0xff000008u)  /* 1 文字入力 */
#define CPU0_IO_CYCLES  (*(volatile unsigned int *)0xff00000cu)  /* 実行済み命令数 */

/* プログラムを終了する (crt0.S)。 */
_Noreturn void __cpu0_halt(int status);

#endif
