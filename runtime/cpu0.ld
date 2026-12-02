/* cpu0.ld - Cpu0 用のリンカスクリプト
 *
 * オリジナルの Verilog 実装 (cpu0.v) に合わせたメモリマップ:
 *
 *   0x00000000 -              ベクタテーブル (crt0.S の _start)
 *                             .text / .rodata / .data / .bss
 *   (.bss の直後) -           ヒープ (上位アドレスに向かって伸びる)
 *              - 0x00ffffff   スタック (下位アドレスに向かって伸びる)
 *   0xff000000                文字出力ポート
 *
 * メモリは 16MB (cpu0.v の MEMSIZE)。リセットされると 0 番地から実行する。
 */

ENTRY(_start)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 0x01000000
}

/* スタック用に確保しておく大きさ。ヒープはここまで使える。 */
__stack_size = 0x00100000;

SECTIONS
{
  .text :
  {
    /* ベクタテーブルは必ず 0 番地に置く */
    KEEP(*(.text.start))
    *(.text .text.*)
  } > RAM

  .rodata :
  {
    *(.rodata .rodata.*)
  } > RAM

  .data :
  {
    *(.data .data.*)
    *(.sdata .sdata.*)
  } > RAM

  .bss (NOLOAD) :
  {
    . = ALIGN(4);
    __bss_start = .;
    *(.bss .bss.*)
    *(.sbss .sbss.*)
    *(COMMON)
    . = ALIGN(4);
    __bss_end = .;
  } > RAM

  . = ALIGN(8);
  __heap_start = .;
  __stack_top  = ORIGIN(RAM) + LENGTH(RAM);
  __heap_end   = __stack_top - __stack_size;
}
