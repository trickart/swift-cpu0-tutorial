# 10. ランタイムとシミュレータ

コンパイラが出力するのは「関数の中身」だけです。プログラムとして動かすには、周辺の部品が必要です。

| 部品 | 場所 | 役割 |
|---|---|---|
| スタートアップコード | `runtime/crt0.S` | `main` を呼べる状態を整える |
| リンカスクリプト | `runtime/cpu0.ld` | メモリ上の配置を決める |
| C ライブラリ（最小限） | `runtime/libc.c` | `putchar`、`malloc`、`memcpy` など |
| compiler-rt builtins | LLVM のソースからビルド | 64 ビット演算、浮動小数点演算など |
| シミュレータ | `sim/` | Cpu0 の実行ファイルを実行する |
| Verilog 実装 | `ref/lbd/lbdex/verilog/cpu0.v` | オリジナルの Cpu0。同じ実行ファイルがそのまま動く |

実行環境の仕様（メモリマップ、リセット、終了、文字出力）は、オリジナルの Verilog 実装が決めています。[01 章](01-cpu0-isa.md#メモリマップリセット終了)にまとめてあります。

## スタートアップコード: `runtime/crt0.S`

Cpu0 はリセットされると 0 番地から実行を始めます。そこに置くのがスタートアップコードです。

```
        .section .text.start, "ax", @progbits
        .globl  _start
_start:
        jmp     .Lreset         # 0x00: リセット
        jmp     .Lhang          # 0x04: アボート
        jmp     .Lhang          # 0x08: 割り込み
        jmp     .Lhang          # 0x0c: エラー

.Lreset:
        # 1. sp = __stack_top (シンボルはリンカスクリプトが定義する)
        lui     $sp, %hi(__stack_top)
        ori     $sp, $sp, %lo(__stack_top)

        # 2. .bss を 0 で埋める
        lui     $a0, %hi(__bss_start)
        ori     $a0, $a0, %lo(__bss_start)
        lui     $a1, %hi(__bss_end)
        ori     $a1, $a1, %lo(__bss_end)
.Lclear_bss:
        beq     $a0, $a1, .Lcall_main
        nop                     # 遅延スロット
        st      $zero, 0($a0)
        addiu   $a0, $a0, 4
        jmp     .Lclear_bss     # jmp には遅延スロットが無い

.Lcall_main:
        # 3. main(0, NULL)
        addu    $a0, $zero, $zero
        addu    $a1, $zero, $zero
        jsub    main
        nop

        # 4. exit(main の戻り値)
        addu    $a0, $v0, $zero
        jsub    exit
        nop
```

ポイントは 4 つあります。

- **ベクタテーブル**: 先頭の 4 つの `jmp` は、リセットや割り込みが起きたときの飛び先です。リセット（0 番地）だけが実際に使われます。
- **`sp` の設定**: リセット直後のレジスタは不定です。コンパイラが生成するコードは「`sp` が有効なスタックを指している」ことを前提にしているので、最初に設定します。
- **`.bss` のクリア**: C では、初期値を書かなかったグローバル変数は 0 で始まる決まりです。しかし何も書かれていないメモリの中身は `0xff` なので、自分で 0 を書き込みます。
- **遅延スロット**: `jmp` 以外の分岐の直後には `nop` を置きます。コンパイラは自動で入れますが、手書きのアセンブリでは自分で書く必要があります。**忘れると「分岐の次の命令がなぜか実行される」という分かりにくいバグになります。**

このファイルは、[05 章](05-mc-layer.md)で作ったアセンブラ（`Cpu0AsmParser`）でアセンブルされます。つまり、**自分で書いたアセンブラの最初の実用的な利用者**です。

**確認**: アセンブルした結果を逆アセンブルして、書いたとおりの命令になっているかを見ます。`_start` が `.text.start` セクションの先頭にあること、ベクタテーブルの `jmp` が 4 つ並んでいること、リンカスクリプトのシンボルと `main`／`exit` への参照が再配置として残っていることが分かります。

```console
$ scripts/build-runtime.sh
$ build/llvm/bin/llvm-objdump -d -r build/runtime/crt0.o
Disassembly of section .text.start:

00000000 <_start>:
       0: 0c 00 00 36  	jmp	12 <_start+0x10>
       4: 50 00 00 36  	jmp	80 <_start+0x58>
       8: 4c 00 00 36  	jmp	76 <_start+0x58>
       c: 48 00 00 36  	jmp	72 <_start+0x58>
      10: 00 00 d0 0f  	lui	$sp, 0
			00000010:  R_CPU0_HI16	__stack_top
      14: 00 00 dd 0d  	ori	$sp, $sp, 0
			00000014:  R_CPU0_LO16	__stack_top
...
      44: 00 00 00 3b  	jsub	0 <_start+0x48>
			00000044:  R_CPU0_PC24	main
      48: 00 00 00 00  	nop
...
```

（出力は `_start` の一部だけを抜粋しています。）実際に動かしての確認は、リンカスクリプトと `exit()` が揃ってから行います（[プログラムの終了](#プログラムの終了)の確認）。

### プログラムの終了

Cpu0 には停止命令がありません。Verilog 実装は「負のアドレスへ分岐したらシミュレーション終了」と決めているので、-1 番地へ `ret` します。

```
__cpu0_halt:
        addu    $v0, $a0, $zero
        addiu   $lr, $zero, -1
        ret     $lr
        nop
```

`exit()`（`runtime/libc.c`）はこれを呼びます。

**確認**: リンカスクリプトと libc まで揃ったら、`main` の戻り値がシミュレータの終了コードになることを確かめます。`sp` の設定、`main` の呼び出し、`exit`、`__cpu0_halt` のどれが欠けても、この結果にはなりません。

```console
$ cat t.c
int main(void) { return 3; }
$ scripts/cpu0-cc -o build/t.elf t.c
$ sim/.build/release/cpu0sim build/t.elf; echo $?
3
```

`.bss` のクリアは、初期値を書かなかったグローバル変数を読んで確かめます。クリアしていれば 0 になります（クリアの処理を飛ばした `crt0.S` で試すと、`0xff` が読めて終了コードは 255 になりました）。

```console
$ cat t.c
int g[2];
int main(void) { return g[1] & 0xff; }
$ scripts/cpu0-cc -o build/t.elf t.c
$ sim/.build/release/cpu0sim build/t.elf; echo $?
0
```

## リンカスクリプト: `runtime/cpu0.ld`

```ld
ENTRY(_start)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 0x01000000
}

SECTIONS
{
  .text :
  {
    /* ベクタテーブルは必ず 0 番地に置く */
    KEEP(*(.text.start))
    *(.text .text.*)
  } > RAM

  .rodata : { *(.rodata .rodata.*) } > RAM
  .data   : { *(.data .data.*) *(.sdata .sdata.*) } > RAM
  .bss (NOLOAD) :
  {
    __bss_start = .;
    *(.bss .bss.*) *(.sbss .sbss.*) *(COMMON)
    __bss_end = .;
  } > RAM

  . = ALIGN(8);
  __heap_start = .;
  __stack_top  = ORIGIN(RAM) + LENGTH(RAM);
  __heap_end   = __stack_top - __stack_size;
}
```

リンカスクリプトは、各セクションをメモリのどこに置くかを指定します。

- `crt0.S` の `_start` は `.text.start` という専用のセクションに入れてあり、スクリプトがそれを先頭（0 番地）に置きます。
- `__bss_start` や `__stack_top` のように、スクリプトの中で定義したシンボルは、C やアセンブリから参照できます。
- メモリは 16MB（`cpu0.v` の `MEMSIZE`）です。

**確認**: リンクした実行ファイルのセクションの配置と、スクリプトが定義したシンボルの値を見ます。`.text` が 0 番地から始まり、`.rodata`、`.data`、`.bss` が順に続いていること、`_start` が 0 番地、`__stack_top` が 16MB（`0x01000000`）、`__bss_start`／`__bss_end` が `.bss` の両端になっていることを確かめます。

```console
$ scripts/cpu0-cc -o build/hello.elf examples/c/hello.c
$ build/llvm/bin/llvm-readelf -S build/hello.elf | grep -E 'Name|\.text|\.rodata|\.data|\.bss'
  [Nr] Name              Type            Address  Off    Size   ES Flg Lk Inf Al
  [ 1] .text             PROGBITS        00000000 001000 002d04 00  AX  0   0  4
  [ 2] .rodata           PROGBITS        00002d04 003d04 000094 00 AMS  0   0  4
  [ 3] .data             PROGBITS        00002d98 003d98 000008 00  WA  0   0  4
  [ 4] .bss              NOBITS          00002da0 003da0 000008 00  WA  0   0  4
$ build/llvm/bin/llvm-nm -n build/hello.elf | grep -E ' _start| __bss| __heap| __stack_[st]'
00000000 T _start
00002da0 B __bss_start
00002da8 B __bss_end
00002da8 B __heap_start
00100000 A __stack_size
00f00000 A __heap_end
01000000 A __stack_top
```

`_start` が 0 番地にあることは、必ずこの方法で確かめてください。cpu0sim は ELF のエントリポイント（`ENTRY(_start)`）から実行を始めるので、`_start` が 0 番地に無くても動いてしまいます。試しに `KEEP(*(.text.start))` の行を消したスクリプトでリンクすると、0 番地には `__cpu0_halt` が、`_start` は `0x10` に置かれ、cpu0sim では `Hello, Cpu0!` と表示されるのに、0 番地から実行を始める Verilog 実装では何も表示せずに終了しました。

## C ライブラリ: `runtime/libc.c`

必要最小限の関数だけを実装しています。

| 分類 | 関数 | 誰が使うか |
|---|---|---|
| 入出力 | `putchar`, `puts`, `printf`, `getchar` | C のサンプル、Swift の `print()` |
| メモリ操作 | `memcpy`, `memmove`, `memset`, `memcmp` | **コンパイラが呼び出しを生成する** |
| ヒープ | `malloc`, `free`, `posix_memalign`, `calloc`, `realloc` | C のサンプル、Swift のクラスや配列 |
| 終了 | `exit`, `abort` | 異常終了時 |
| 乱数 | `arc4random_buf` | Swift の `Dictionary`／`Set` |
| 数学関数 | `ceil`, `floor`, `trunc` など | Swift の `Dictionary`（容量の計算） |
| スタック保護 | `__stack_chk_guard`, `__stack_chk_fail` | Swift |

`memcpy` などは、ソースコードに書いていなくても必要になります。LLVM は構造体のコピーや配列の初期化を `memcpy`／`memset` の呼び出しに変換することがあるからです。

文字出力は、メモリマップド I/O への 1 バイトの書き込みです。

```c
#define CPU0_IO_PUTCHAR (*(volatile unsigned char *)0xff000000u)

int putchar(int c) {
  CPU0_IO_PUTCHAR = (unsigned char)c;
  return c;
}
```

これは次のような命令になります。

```
putchar:
	lui	$v0, 65280           # v0 = 0xff000000
	sb	$a0, 0($v0)          # 0xff000000 への 1 バイト書き込み → 1 文字出力
	addu	$v0, $a0, $zero
	ret	$lr
	nop
```

ヒープは、K&R の `malloc` と同じ「アドレス順のフリーリスト + first fit」方式です。Swift はオブジェクトの確保と解放を頻繁に行うので、解放した領域を再利用できる実装にしています。

**確認**: 関数がどういう命令になったかは、ライブラリを直接逆アセンブルして確かめられます（出力は関数の部分だけを抜粋しています）。

```console
$ scripts/build-runtime.sh
$ build/llvm/bin/llvm-objdump -d --disassemble-symbols=putchar build/runtime/libc.a
00000000 <putchar>:
       0: 00 ff 20 0f  	lui	$v0, 65280
       4: 00 00 42 05  	sb	$a0, 0($v0)
       8: 00 00 24 11  	addu	$v0, $a0, $zero
       c: 00 00 e0 3c  	ret	$lr
      10: 00 00 00 00  	nop
```

動作は、足した関数を呼ぶ小さなプログラムを実行して確かめます。

```console
$ cat t.c
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
  char *p = malloc(16);
  memcpy(p, "malloc ok", 10);
  printf("%s %d %x\n", p, -42, 255);
  free(p);
  return 0;
}
$ scripts/cpu0-cc -o build/t.elf t.c
$ sim/.build/release/cpu0sim build/t.elf
malloc ok -42 ff
```

必要な関数が足りないときは、リンクが `ld.lld: error: undefined symbol: puts` のようなエラーになるので、そのたびに足していけます。コンパイラが生成する呼び出しは、オブジェクトファイルの未定義シンボルを見ると分かります。次の例では、ソースに書いていない `memcpy` が必要になっています。

```console
$ cat t.c
struct S { int a[16]; };
void copy(struct S *d, const struct S *s) { *d = *s; }
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 -c t.c -o t.o
$ build/llvm/bin/llvm-nm -u t.o
         U memcpy
```

## compiler-rt builtins

LLVM は、ターゲットが直接実行できない演算を**ライブラリ関数の呼び出し**に変換します。Cpu0 では次のようなものがあります。

| 演算 | 呼ばれる関数 |
|---|---|
| 64 ビットの除算・剰余 | `__divdi3`, `__udivdi3`, `__moddi3`, `__umoddi3` |
| 64 ビットのシフト（シフト量が変数） | `__ashldi3`, `__lshrdi3`, `__ashrdi3` |
| `double` の四則演算 | `__adddf3`, `__subdf3`, `__muldf3`, `__divdf3` |
| `float` の四則演算 | `__addsf3`, `__subsf3`, `__mulsf3`, `__divsf3` |
| 浮動小数点の比較 | `__ltdf2`, `__gedf2`, `__eqdf2` など |
| 整数 ⇔ 浮動小数点の変換 | `__floatsidf`, `__fixdfsi` など |
| `float` ⇔ `double` の変換 | `__extendsfdf2`, `__truncdfsf2` |

これらの実体は、LLVM プロジェクトの compiler-rt（`compiler-rt/lib/builtins/`）にあります。C で書かれているので、**自分のバックエンドでコンパイルすれば Cpu0 用のライブラリになります**。`runtime/Makefile` は、必要なファイルを選んでコンパイルし、`libbuiltins.a` にまとめます。

compiler-rt の約 80 個のファイルは、バックエンドの良いテストにもなります。64 ビット演算やビット操作を多用する、ある程度複雑な C のコードだからです。

**確認**: コンパイラがどの関数を呼ぶかは、オブジェクトファイルの未定義シンボルで分かります。それが `libbuiltins.a` に入っていれば、リンクできます（入っていなければ、リンクが `undefined symbol: __divdi3` のようなエラーになります）。

```console
$ scripts/build-runtime.sh
$ cat t.c
long long quot(long long a, long long b) { return a / b; }
double add(double a, double b) { return a + b; }
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 -c t.c -o t.o
$ build/llvm/bin/llvm-nm -u t.o
         U __adddf3
         U __divdi3
$ build/llvm/bin/llvm-nm -A build/runtime/libbuiltins.a | grep -E ' T __(divdi3|adddf3)$'
build/runtime/libbuiltins.a:divdi3.o: 00000000 T __divdi3
build/runtime/libbuiltins.a:adddf3.o: 00000000 T __adddf3
```

計算結果が正しいかは、`examples/c/test.c` を実行して確かめます。64 ビット演算や浮動小数点演算の結果を期待値と比べるテストで、全て成功すると最後に次の行を表示し、終了コード 0 で終わります。

```console
$ scripts/cpu0-cc -o build/test.elf examples/c/test.c
$ sim/.build/release/cpu0sim build/test.elf | tail -1
ALL PASSED (0 failures)
```

## ビルドと実行

```console
$ scripts/build-runtime.sh          # crt0.o, libc.a, libbuiltins.a を作る
$ scripts/build-sim.sh              # シミュレータを作る
$ scripts/cpu0-cc -o build/hello.elf examples/c/hello.c
$ sim/.build/release/cpu0sim build/hello.elf
Hello, Cpu0!
```

`scripts/cpu0-cc` は、次の 2 つを行う短いシェルスクリプトです。

```console
# 1. コンパイル
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 \
    -isystem runtime/include -c hello.c -o hello.o

# 2. リンク
$ build/llvm/bin/ld.lld -T runtime/cpu0.ld -o hello.elf \
    build/runtime/crt0.o hello.o build/runtime/libc.a build/runtime/libbuiltins.a
```

- `-ffreestanding` … 標準ライブラリが存在しない環境であることを伝えます。
- `-isystem runtime/include` … `runtime/include/` の `stdio.h` などを使います。`stdint.h`、`stddef.h`、`stdarg.h` は clang 自身が持っています。

## オリジナルの Verilog 実装で動かす

同じ実行ファイルを、lbd の Verilog 実装（`ref/lbd/lbdex/verilog/cpu0.v`）で動かせます。`cpu0.v` には一切手を加えていません。Verilog シミュレータの [Icarus Verilog](https://steveicarus.github.io/iverilog/)（`brew install icarus-verilog`）が必要です。

```console
$ scripts/cpu0-verilog build/hello.elf
WARNING: .../cpu0.v:502: $readmemh(cpu0.hex): Not enough words in the file for the requested range [0:16777215].
taskInterrupt(001)
Hello, Cpu0!
total cpu cycles = 650
RET to PC < 0, finished!
.../cpu0.v:446: $finish called at 13010 (1s)
```

`Hello, Cpu0!` がプログラムの出力で、それ以外は Verilog シミュレータ自身のメッセージです（先頭の警告は「`cpu0.hex` が 16MB より小さい」というだけで、無害です）。`-q` を付けるとプログラムの出力だけになります。

```console
$ scripts/cpu0-verilog -q build/hello.elf
Hello, Cpu0!
```

### `cpu0-verilog` がしていること

`cpu0.v` は ELF を読めません。カレントディレクトリの 2 つのファイルからプログラムを読み込みます。

| ファイル | 内容 |
|---|---|
| `cpu0.hex` | メモリの 0 番地から順に並べたバイト列（16 進のテキスト） |
| `cpu0.config` | エンディアンの設定（`1` = リトルエンディアン） |

そこで、スクリプトは次のことをします。

```console
# cpu0.v をコンパイルする (初回だけ)。-D CPU0II で slt/beq/bne などを有効にする
$ iverilog -D CPU0II -o build/verilog/cpu0IIs ref/lbd/lbdex/verilog/cpu0.v

# ELF から、メモリに置く中身だけを取り出す
$ build/llvm/bin/llvm-objcopy -O binary hello.elf cpu0.bin

# 1 バイトずつの 16 進テキストにする
$ od -An -v -tx1 cpu0.bin > cpu0.hex
$ echo 1 > cpu0.config

# 実行
$ vvp -n build/verilog/cpu0IIs
```

リンカスクリプトでプログラムを 0 番地から配置しているので、`llvm-objcopy -O binary` の出力がそのまま「0 番地からのメモリの中身」になります。

**確認**: `cpu0.hex` の先頭が、リセットベクタの `jmp`（`0c 00 00 36`）から始まっていることを見ます。

```console
$ head -1 cpu0.hex
           0c  00  00  36  50  00  00  36  4c  00  00  36  48  00  00  36
```

スクリプト全体は、cpu0sim と出力を比べて確かめます。`diff` が何も表示しなければ一致しています。

```console
$ sim/.build/release/cpu0sim build/hello.elf > sim.txt
$ scripts/cpu0-verilog -q build/hello.elf > verilog.txt
$ diff sim.txt verilog.txt
```

### cpu0sim との違い

cpu0sim は `cpu0.v` と同じ結果になるように作ってあり、`scripts/run-tests.sh` は全てのテストについて**両者の出力が完全に一致すること**を確認しています。その上で、cpu0sim にはデバッグ用の機能を足してあります。

| | cpu0sim | Verilog 実装 |
|---|---|---|
| 速度（手元の環境での目安） | 毎秒数千万命令 | 毎秒 2〜3 万命令 |
| 入力 | ELF をそのまま読む | `cpu0.hex` に変換が必要 |
| 終了コード | 返す（終了時の `v0`、または `exit()` の引数） | 返さない |
| トレース、対話デバッガ、シンボル表示 | あり | `-D TRACE` でレジスタの変化を表示できる |
| 範囲外のメモリアクセス、未定義命令 | エラーにして停止 | 黙って続行 |
| 文字入力（`getchar`） | あり | なし |

普段の開発は cpu0sim で行い、Verilog 実装は「本物の CPU の定義と食い違っていないか」の確認に使う、という使い分けを想定しています。

Verilog 実装は 1 命令を 5 クロックで実行するので、`total cpu cycles` を 5 で割ると実行命令数になります。cpu0sim の `-s` が表示する命令数と比べると、両者が同じ経路を実行したことを確かめられます（`exit()` を呼ぶプログラムでは、cpu0sim が終了ポートへの書き込みの時点で止まるぶん、数命令だけ少なくなります）。

## シミュレータ: cpu0sim

`sim/` は Swift で書いたシミュレータです（ホストの Mac で動く、普通の Swift プログラムです）。

```
sim/
├── Package.swift
├── Sources/
│   ├── Cpu0Core/                 ライブラリ (UI を持たない)
│   │   ├── Instruction.swift     命令のデコード、逆アセンブラ
│   │   ├── Memory.swift          メモリ、メモリマップド I/O
│   │   ├── CPU.swift             レジスタ、命令の実行
│   │   └── ELF.swift             ELF ローダ、シンボルテーブル
│   └── cpu0sim/
│       └── main.swift            コマンドライン、トレース、対話デバッガ
└── Tests/Cpu0CoreTests/          単体テスト
```

### CPU の実装

中心は `CPU.step()` で、1 命令を実行します。構造は単純な「フェッチ → デコード → 実行」です。

```swift
public func step() throws {
    // フェッチ
    let inst = Instruction(try memory.read32(pc))

    // 次に実行する命令のアドレス。
    //   * 通常は次の命令 (pc + 4)
    //   * 直前の命令が遅延スロットつきの分岐だったら、いま実行している
    //     のが遅延スロットなので、この命令の後で分岐先へ移る
    var nextPC = delayedTarget ?? (pc &+ 4)
    delayedTarget = nil

    // デコード
    guard let op = inst.opcode else {
        throw Trap.illegalInstruction(word: inst.word)
    }
    ...

    // 実行
    switch op {
    case .addiu:
        set(rb &+ simm)
    case .ld:
        set(try memory.read32(rb &+ simm))
    case .jmp:
        // jmp だけは遅延スロットを持たず、すぐに分岐する
        nextPC = branchTarget(inst.simm24)
    case .beq:
        if r[a] == rb { branchDelayed(to: branchTarget(inst.simm16)) }
    case .jsub:
        r[Reg.lr] = linkAddress          // pc + 8
        branchDelayed(to: branchTarget(inst.simm24))
    ...
    }

    pc = nextPC
    instructionCount &+= 1

    // 負のアドレスへ分岐したらプログラム終了
    if pc & 0x8000_0000 != 0 {
        throw Trap.exit(code: r[Reg.v0])
    }
}
```

遅延スロットは「分岐先を覚えておき、次の 1 命令を実行した後で `pc` に入れる」という形で実装しています（`delayedTarget`）。

命令の意味を確認したいときは、このファイルを見るのが最も読みやすいはずです。正式な定義は `cpu0.v` ですが、同じ内容を Swift で書き直したものになっています。

**確認**: 命令の実装を書き換えたら、まず単体テストを通します。

```console
$ scripts/build-sim.sh
$ swift test --package-path sim
```

個々の命令の動きは、手書きの短いアセンブリをトレース付きで実行すると確かめられます。ランタイムは要りません。次の例は遅延スロットの確認で、`jsub` の次の `addiu` が実行されてから分岐していること（`a0` が 11 になる）、`lr` に `jsub` のアドレス + 8 が入ることが分かります。

```console
$ cat t.s
        .globl  _start
_start: addiu   $a0, $zero, 1
        jsub    f
        addiu   $a0, $a0, 10    # 遅延スロット: 分岐の前に実行される
        ret     $lr             # 到達しない
        nop
f:      addu    $v0, $a0, $zero
        addiu   $lr, $zero, -1
        ret     $lr             # -1 番地へ ret → 終了 (終了コードは v0)
        nop
$ build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj t.s -o t.o
$ build/llvm/bin/ld.lld --image-base=0 -Ttext=0 t.o -o build/t.elf
$ sim/.build/release/cpu0sim -t -s build/t.elf; echo $?
00000000:  09400001  addiu  $a0, $zero, 1            # a0=00000001
00000004:  3b00000c  jsub   0x00000014               # lr=0000000c
00000008:  0944000a  addiu  $a0, $a0, 10             # a0=0000000b
00000014:  11240000  addu   $v0, $a0, $zero          # v0=0000000b
00000018:  09e0ffff  addiu  $lr, $zero, -1           # lr=ffffffff
0000001c:  3ce00000  ret    $lr
00000020:  00000000  nop
cpu0sim: 7 命令を実行しました
11
```

同じファイルを Verilog 実装で動かすと、実行した命令数を突き合わせられます（35 クロック ÷ 5 = 7 命令）。

```console
$ scripts/cpu0-verilog build/t.elf 2>&1 | grep 'total cpu cycles'
total cpu cycles = 35
```

### 使い方

```console
$ sim/.build/release/cpu0sim --help
使い方: cpu0sim [オプション] program.elf

オプション:
  -t, --trace          実行した命令と、変化したレジスタを 1 行ずつ表示する
  -d, --debug          対話デバッガで起動する (起動後 help でコマンド一覧)
  -b, --break <位置>   ブレークポイントを設定して対話デバッガで起動する
                       (位置はアドレスまたはシンボル名。複数指定可)
  -s, --stats          終了時に実行命令数を表示する
  -m, --memory <MB>    メモリサイズ (既定 16)
  -n, --max <命令数>   指定した命令数を実行したら打ち切る
  -h, --help           このヘルプ

メモリマップド I/O:
  0xff000000  書き込み: 文字出力 (Verilog 実装と共通)
  0xff000004  書き込み: 書いた値を終了コードにして終了  (以下は独自拡張)
  0xff000008  読み出し: 1 文字入力 (EOF は 0xffffffff)
  0xff00000c  読み出し: 実行済み命令数

プログラムは、負のアドレスへ分岐する (リセット直後の lr = -1 へ ret する)
か、0xff000004 に書き込むと終了する。
終了コード: プログラムの終了コード。シミュレータ自身のエラーは 125 以上。
```

プログラムの終了コードが、そのままシミュレータの終了コードになります。

### トレース

`-t` を付けると、実行した命令と、それによって変化したレジスタを表示します。

```console
$ sim/.build/release/cpu0sim -t build/hello.elf
<_start>:
00000000:  3600000c  jmp    0x00000010 <_start+0x10>
00000010:  0fd00100  lui    $sp, 256                 # sp=01000000
00000014:  0ddd0000  ori    $sp, $sp, 0
00000018:  0f400000  lui    $a0, 0
0000001c:  0d442da0  ori    $a0, $a0, 11680          # a0=00002da0
...
00000044:  3b000024  jsub   0x0000006c <main>        # lr=0000004c
00000048:  00000000  nop

<main>:
0000006c:  09ddfff8  addiu  $sp, $sp, -8             # sp=00fffff8
00000070:  02ed0004  st     $lr, 4($sp)
00000074:  0f200000  lui    $v0, 0
00000078:  0d422d2b  ori    $a0, $v0, 11563          # a0=00002d2b
0000007c:  3b000040  jsub   0x000000c0 <puts>        # lr=00000084
00000080:  00000000  nop
...
```

2 列目は命令ワード（メモリ上のバイト列ではなく、32 ビットの値）です。`jsub` の行で `lr` に入る値が「`jsub` のアドレス + 8」になっていること、その次の行で遅延スロットの `nop` が実行されてから `main` に移っていることが分かります。

トレースは標準エラーに出るので、`2>trace.log` でファイルに保存できます。プログラムの出力（標準出力）とは混ざりません。

バックエンドのバグを調べるときは、「期待どおりに動く版」と「動かない版」のトレースを `diff` で比べると、最初に食い違う命令がすぐ分かります（たとえば `-O0` と `-O2`）。

### 対話デバッガ

```console
$ sim/.build/release/cpu0sim -b main build/hello.elf
cpu0sim デバッガ (help でコマンド一覧)
00000000:  3600000c  jmp    0x00000010 <_start+0x10>
(cpu0) c
ブレークポイントで停止:
0000006c:  09ddfff8  addiu  $sp, $sp, -8
(cpu0) s
00000070:  02ed0004  st     $lr, 4($sp)
(cpu0) r
  zero 00000000   at   00000000   v0   00000000   v1   00000000
  a0   00000000   a1   00000000   t9   00000000   t0   00000000
  t1   00000000   s0   00000000   s1   00000000   gp   00000000
  fp   00000000   sp   00fffff8   lr   0000004c   sw   00000000
  pc   00000070 <main+0x4>   hi 00000000   lo 00000000
```

| コマンド | 省略形 | 動作 |
|---|---|---|
| `step [n]` | `s` | n 命令実行する |
| `next` | `n` | 1 命令実行する。関数呼び出しは戻ってくるまで進める |
| `continue` | `c` | ブレークポイントか終了まで実行する |
| `break <位置>` | `b` | ブレークポイントを設定する（`0x6c`、`main`、`main+8`） |
| `delete <位置>` | `d` | ブレークポイントを解除する |
| `info` | `i` | ブレークポイント一覧 |
| `regs` | `r` | レジスタを表示する |
| `mem <位置> [n]` | `m` | メモリを n ワード表示する |
| `disas [位置] [n]` | `x` | 逆アセンブルする |
| `sym <名前>` | | シンボルのアドレスを表示する |
| `trace on\|off` | `t` | トレース表示を切り替える |
| `quit` | `q` | 終了する |

空行は直前のコマンドの繰り返しです（`s` の後は Enter を押すだけで 1 命令ずつ進められます）。

### 異常の検出

cpu0sim は次の場合に実行を止め、その時点の命令とレジスタを表示します（Verilog 実装は、どちらの場合も黙って実行を続けます）。

- RAM の範囲外（16MB 以上）へのアクセス
- 未定義のオペコード

```console
cpu0sim: 不正なメモリ読み出し: アドレス 0x02000004
  00000084:  01220004  ld     $v0, 4($v0)
  zero 00000000   at   00000000   v0   02000000   v1   00000000
  a0   00000000   a1   00000000   t9   00000000   t0   00000000
  t1   00000000   s0   00000000   s1   00000000   gp   00000000
  fp   00000000   sp   01000000   lr   0000004c   sw   00000000
  pc   00000084 <main+0xc>   hi 00000000   lo 00000000
```

`pc` の横に関数名とオフセットが出るので、`llvm-objdump -d` の出力と突き合わせて原因を探せます。

プログラムが 0 番地から配置されているため、**null ポインタの読み出しは検出できません**（0 番地にはベクタテーブルがあり、普通に読めてしまいます）。null ポインタ経由の関数呼び出しは、0 番地のリセットベクタに飛ぶので、プログラムが最初からやり直しになります。

何も書かれていないメモリは `0xff` で埋まっているので、初期化していない変数を読むと `0xffffffff`（-1）のような値になります。暴走して未使用の領域を実行しようとした場合は、`0xffffffff` が未定義の命令なので、そこで止まります。

### 既存のツールとの併用

シミュレータが読むのは普通の ELF ファイルなので、LLVM のツールがそのまま使えます。

```console
$ build/llvm/bin/llvm-objdump -d build/hello.elf          # 全体の逆アセンブル
$ build/llvm/bin/llvm-nm -n build/hello.elf               # シンボルをアドレス順に
$ build/llvm/bin/llvm-readelf -S build/hello.elf          # セクションの配置
$ build/llvm/bin/llvm-objdump -d -S build/hello.elf       # ソースと対応させて表示 (-g でコンパイルした場合)
```

`llvm-objdump` はメモリ上のバイト列をそのまま表示するので、リトルエンディアンでは命令ワードが逆順に見えます（`f8 ff dd 09` が `0x09ddfff8`）。cpu0sim のトレースは命令ワードとして表示します。

## テスト

```console
$ swift test --package-path sim       # シミュレータの単体テスト
$ scripts/run-tests.sh                # C と Swift のサンプルを、cpu0sim と Verilog 実装の両方で実行
```

`examples/c/test.c` は、整数演算、64 ビット演算、浮動小数点、関数呼び出し、構造体、ヒープなどを実際に実行して確かめるテストです。全て成功すると終了コード 0 で終わります。

## 手で書くときのヒント

- シミュレータは、バックエンドより先に（少なくとも並行して）作ることを勧めます。MC 層ができた段階で、手書きのアセンブリを動かして命令の意味を確認できます。
- 自作のシミュレータと Verilog 実装で同じプログラムを動かして出力を比べるのは、命令の意味の取り違えを見つける確実な方法です。実際、`sltiu` の即値の扱いや遅延スロットは、Verilog 実装を読んで初めて分かる仕様でした。
- 最初は `-t` のトレース表示だけあれば十分です。対話デバッガは後から足せます。
- 「Hello World が動く」までに必要なのは、`crt0.S`、リンカスクリプト、`putchar` だけです。`malloc` や compiler-rt は、必要になった時点で足せば間に合います。
