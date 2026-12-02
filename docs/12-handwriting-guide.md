# 12. 手で書き直すためのガイド

この章は、ここまでの内容を自分の手で書き直すときの進め方をまとめたものです。

## 基本方針

1. **常に動く状態を保ちながら、少しずつ機能を足す。** 一度に全部を書いてからビルドすると、エラーの原因を絞り込めません。
2. **各段階で、目に見える確認をする。** `llc` の出力、`llvm-objdump` の逆アセンブル結果、シミュレータの実行結果のどれかで、足した機能が動いたことを確かめます。
3. **分からなくなったら既存のバックエンドを読む。** LLVM の API は変わり続けているので、古い資料よりも、同じソースツリーにある現役のバックエンドが最も信頼できる手本です。

## 準備

書き始める前に、**Cpu0 を含まない状態の LLVM を一度フルビルド**しておきます。

```console
$ git clone --depth 1 --branch swift-6.4.2-RELEASE https://github.com/swiftlang/llvm-project.git
$ cmake -G Ninja -S llvm-project/llvm -B build \
    -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_ENABLE_PROJECTS="clang;lld" -DLLVM_TARGETS_TO_BUILD="AArch64"
$ ninja -C build
```

こうしておくと、以降はバックエンドのファイルだけが再コンパイルされ、試行錯誤のサイクルが数十秒になります。

完成版（このプロジェクトの `swift-project/llvm-project`）は別のディレクトリに置いたままにして、いつでも見比べられるようにしておくと便利です。

## 進め方（マイルストーン）

次の順序を勧めます。各段階で必要になるファイルと、確認方法を示します。

> この順序は「完成版を作った経験から、こう進めると良い」という提案です。途中の各段階を個別にビルドして検証したものではないので、ビルドを通すために後の段階のファイルの一部（空の関数など）が先に必要になることがあります。その場合は、エラーメッセージが要求しているものを最小限だけ足してください。

### M1. 何もしない関数がアセンブリになる

**目標**: 次の IR から `ret $lr` が出力される（遅延スロットの `nop` は M4 で足します）。

```llvm
define void @f() {
  ret void
}
```

```console
$ build/bin/llc -mtriple=cpu0el-none-none-elf f.ll -o -
f:
	ret	$lr
```

ここが最初にして最大の山です。LLVM のバックエンドは、多くの部品が揃わないとリンクすら通らないためです。

| 分類 | 必要なもの | 章 |
|---|---|---|
| 既存ファイルの変更 | `Triple.h`／`Triple.cpp`、`llvm/CMakeLists.txt` | 03 |
| ビルド定義 | `Cpu0/CMakeLists.txt`、`TargetInfo/CMakeLists.txt`、`MCTargetDesc/CMakeLists.txt` | |
| TableGen | `Cpu0.td`、`Cpu0RegisterInfo.td`、`Cpu0CallingConv.td`（`RetCC_Cpu0` と `CSR` だけ）、`Cpu0InstrFormats.td`、`Cpu0InstrInfo.td`（`ADDiu`、`ADDu`、`LD`、`ST`、`RET`、`RetLR`、`ADJCALLSTACKDOWN`／`UP` 程度） | 04 |
| TargetInfo | `Cpu0TargetInfo.{h,cpp}` | 03 |
| MC 層（最小限） | `Cpu0MCTargetDesc.{h,cpp}`、`Cpu0MCAsmInfo.{h,cpp}`、`Cpu0InstPrinter.{h,cpp}` | 05 |
| コード生成 | `Cpu0TargetMachine`、`Cpu0Subtarget`、`Cpu0RegisterInfo`、`Cpu0FrameLowering`（プロローグは空でよい）、`Cpu0InstrInfo`（`RetLR` の展開）、`Cpu0ISelLowering`（`LowerReturn` と、引数なしの `LowerFormalArguments`）、`Cpu0ISelDAGToDAG`、`Cpu0SelectionDAGInfo`、`Cpu0MachineFunctionInfo.h`、`Cpu0AsmPrinter`、`Cpu0MCInstLower` | 06 |

アセンブリを出力するだけなら、`MCCodeEmitter`、`AsmBackend`、`AsmParser`、`Disassembler` はまだ要りません。`CMakeLists.txt` の `tablegen(...)` の行も、使うものだけにします（`AsmParser` と `Disassembler` のサブディレクトリが無ければ、それらの初期化関数は呼ばれません）。

**よくあるつまずき**

- `LLVMInitializeCpu0...` が未定義というリンクエラー → 関数名の綴りか、`extern "C"` を確認
- `llc --version` に `cpu0` が出ない → `LLVM_EXPERIMENTAL_TARGETS_TO_BUILD=Cpu0` を付けて cmake をやり直す
- TableGen のエラー → 命令を 1 つずつ足して、どの定義が原因かを特定する

### M2. 計算ができる

**目標**: 引数を受け取り、計算して返す関数がコンパイルできる。

```llvm
define i32 @f(i32 %a, i32 %b) {
  %c = add i32 %a, %b
  %d = mul i32 %c, 100000
  ret i32 %d
}
```

| 足すもの | 章 |
|---|---|
| `CC_Cpu0`（レジスタ渡しだけ）、`LowerFormalArguments` のレジスタ渡し | 07 |
| 算術・論理・シフト命令とそのパターン | 04 |
| 定数の生成（`immSExt16` などの `PatLeaf`、`lui` + `ori` のパターン） | 04 |
| `copyPhysReg` | 08 |
| 定数 0 を `zero` レジスタにする処理（`Select()`） | 06 |

`-debug-only=isel` で DAG を見ながら進めると、パターンがどう使われるかがよく分かります。

### M3. オブジェクトファイルが出力できる

**目標**: `.o` を出力し、逆アセンブルして元に戻る。

```console
$ build/bin/llc -mtriple=cpu0el-none-none-elf -filetype=obj f.ll -o f.o
$ build/bin/llvm-objdump -d f.o
```

| 足すもの | 章 |
|---|---|
| ELF 関連の既存ファイルの変更（`ELF.h`、`Cpu0.def` ほか） | 03 |
| `Cpu0MCCodeEmitter.cpp`、`Cpu0AsmBackend.cpp`、`Cpu0ELFObjectWriter.cpp`、`Cpu0FixupKinds.h` | 05 |
| `Disassembler/Cpu0Disassembler.cpp` | 05 |
| `AsmParser/Cpu0AsmParser.cpp` | 05 |

逆アセンブラがあると、エンコーディングの間違いを目で見つけられます。アセンブラ（`AsmParser`）は、次の M4 でスタートアップコードを書くのに必要です。

### M4. シミュレータで動く

**目標**: 手書きのアセンブリと、コンパイルした関数が、シミュレータで動く。

| 足すもの | 章 |
|---|---|
| シミュレータ（最初はトレース表示だけで十分） | 10 |
| `Cpu0DelaySlotFiller.cpp`、td の `hasDelaySlot` | 08 |
| `lld/ELF/Arch/Cpu0.cpp` | 09 |
| `runtime/crt0.S`、`runtime/cpu0.ld` | 10 |

まず、手書きのアセンブリだけで動かします。

```
# t.s
        .globl _start
_start:
        addiu $a0, $zero, 40
        addiu $a1, $zero, 2
        addu  $v0, $a0, $a1
        ret   $lr               # リセット直後の lr は -1。負のアドレスへ分岐すると終了
        nop                     # 遅延スロット
```

```console
$ build/bin/llvm-mc -triple=cpu0el -filetype=obj t.s -o t.o
$ build/bin/ld.lld -e _start -Ttext=0 --image-base=0 t.o -o t.elf
$ cpu0sim -t t.elf; echo $?       # 終了コードは v0 の値 = 42
```

これが動けば、アセンブラ・リンカ・シミュレータの 3 つが、命令のエンコーディングについて同じ理解をしていることになります。同じ `t.elf` を Verilog 実装でも動かせます（`scripts/cpu0-verilog`）。

この段階で、遅延スロットを埋めるパス（`Cpu0DelaySlotFiller`）も入れておきます。これが無いと、コンパイルした関数は `ret` や `jsub` の直後の命令を余分に実行してしまい、正しく動きません。**この段階で「計算結果を終了コードで返す」方法を確立しておくと、以降の全ての確認が楽になります。**

### M5. メモリとスタックが使える

**目標**: ローカル変数（`alloca`）とポインタ経由のアクセスが動く。

| 足すもの | 章 |
|---|---|
| ロード／ストア命令とパターン、`SelectAddr()` | 04, 06 |
| フレームインデックスの選択（`Select()` の `ISD::FrameIndex`） | 06 |
| `emitPrologue()`／`emitEpilogue()`、`eliminateFrameIndex()` | 07 |
| `storeRegToStackSlot()`／`loadRegFromStackSlot()` | 08 |
| `i8`／`i16` の拡張ロード、`SIGN_EXTEND_INREG` の `Expand` | 06 |

clang の `-O0` が出力する IR は、全ての変数をスタックに置くので、この段階の良いテストになります（clang の対応は M7 ですが、他のターゲット用に出力した IR のトリプルを書き換えても試せます）。

### M6. 分岐とループが使える

**目標**: `if` とループを含む関数が動く。

| 足すもの | 章 |
|---|---|
| `slt` 系の命令、`setcc` のパターン | 04 |
| `beq`／`bne`／`jmp`、`brcond` のパターン | 04 |
| `BR_CC`、`SELECT_CC` の `Expand` | 06 |
| `select` のパターン（`movz`／`movn`） | 04 |
| `analyzeBranch()` など（後回しでもよい） | 08 |

### M7. 関数が呼べる

**目標**: C の Hello World が動く。

| 足すもの | 章 |
|---|---|
| `LowerCall()`、スタック渡しの引数 | 07 |
| `jsub`／`jalr` と `Cpu0ISD::CALL` | 04 |
| シンボルのアドレス（`GlobalAddress` の `Custom`、`Cpu0ISD::HI`／`LO`） | 06 |
| clang の `Cpu0TargetInfo` と ABI | 09 |
| `runtime/libc.c`（まずは `putchar` と `puts`） | 10 |

```console
$ scripts/cpu0-cc -o hello.elf examples/c/hello.c && cpu0sim hello.elf
Hello, Cpu0!
```

### M8. C のテストが全て通る

**目標**: `examples/c/test.c` が `-O0` と `-O2` の両方で通る。

残りの機能を、テストが要求する順に足していきます。

| 足すもの | 章 |
|---|---|
| 除算・剰余・上位乗算の擬似命令と展開 | 04, 08 |
| 64 ビット演算のための `Expand` 指定 | 06 |
| compiler-rt builtins のビルド | 10 |
| 可変長引数（`VASTART`、`CCIfVarArg`） | 07 |
| 構造体の値渡し（`byval`） | 07 |
| 大きなフレーム（`at` レジスタの利用）、可変長 `alloca`、フレームポインタ | 07 |
| `BranchRelaxation` | 08 |
| ジャンプテーブル、間接分岐 | 04, 06 |
| `malloc`／`free`、`printf` | 10 |

compiler-rt のビルドは、それ自体がバックエンドのテストになります。`Cannot select` などのエラーが出たら、その都度対処します。

### M9. Swift が動く

**目標**: `examples/swift/hello.swift`、続いて `examples/swift/test.swift` が動く。

| 足すもの | 章 |
|---|---|
| swiftcc（`CCIfSwiftSelf`、`CCIfSwiftError`、`supportSwiftError()`、`CSR_SwiftError`） | 11 |
| clang の `SwiftABIInfo`、`checkCallingConvention()` | 09 |
| `LowerAtomicPass` | 06 |
| 再配置モデルを static に固定 | 11 |
| Swift コンパイラの変更とビルド、Embedded Swift 標準ライブラリのビルド | 11 |
| libc に `posix_memalign`、`arc4random_buf`、`ceil` など | 10 |

Swift コンパイラをビルドする前に、swiftcc の動作を `llc` で確認しておくと効率的です（`llvm/test/CodeGen/Cpu0/swiftcc.ll` のような IR を手で書く）。

## デバッグの道具箱

### コンパイラが落ちる／エラーになる

| 症状 | 調べ方 |
|---|---|
| `Cannot select: ...` | エラーに表示される DAG ノードに対応するパターンが無い。パターンを足すか、`setOperationAction(..., Expand)` にする |
| アサーション | メッセージとスタックトレースから、どのパスで落ちたかを見る。`-print-before=<パス名>` で直前の状態を確認する |
| `Bad machine code: ...` | `-verify-machineinstrs` の報告。命令の定義（オペランド、`Defs`／`Uses`、`isTerminator` など）か、`BuildMI` の使い方が間違っている |
| Swift コンパイラが落ちる | `swiftc -emit-bc` で LLVM IR を取り出し、`llc` で再現させる |

問題の関数を取り出して小さくするには、次のツールが使えます。

```console
$ build/bin/llvm-extract -func=問題の関数名 big.bc -o small.bc
$ build/bin/llvm-dis small.bc -o small.ll          # 人間が読める形に
$ build/bin/llvm-reduce --test=./crash.sh big.ll   # 落ちる最小の IR に自動で縮める
```

### コンパイルは通るが、実行結果がおかしい

1. **最適化レベルを変えて比べる。** `-O0` で動いて `-O2` で動かない（またはその逆）なら、違いのある部分が怪しい。
2. **シミュレータのトレース（`-t`）を見る。** 関数呼び出しの前後で、引数レジスタ、戻り値レジスタ、`sp`、`lr` が期待どおりかを確認する。
3. **問題を小さくする。** テストを 1 項目ずつに分け、失敗する最小のプログラムを作る。
4. **アセンブリを読む。** `clang -S` や `swiftc -emit-assembly` の出力を、IR と見比べる。

経験上、原因として多いのは次のものです。

| 原因 | 典型的な症状 |
|---|---|
| 呼出規約の食い違い（引数の位置、保存レジスタ） | 関数呼び出しの後で値が壊れる |
| フレームのオフセット計算の間違い | ローカル変数が互いを上書きする、戻りアドレスが壊れて暴走する |
| 符号拡張とゼロ拡張の取り違え | 負の数や 128 以上の `char` でだけ結果がおかしい |
| PC 相対オフセットの基準のずれ | 分岐先が 4 バイトずれる |
| 遅延スロットの `nop` の入れ忘れ（手書きのアセンブリ） | 分岐の次の命令が余分に実行される |
| エンディアンの取り違え | 64 ビット値の上位と下位が入れ替わる |
| 命令の `Defs`／`Uses` の書き忘れ | 最適化ありのときだけ値が壊れる |

### よく使うコマンド

```console
# コード生成の各段階を見る
$ llc -mtriple=cpu0el-none-none-elf t.ll -debug-only=isel -o /dev/null
$ llc -mtriple=cpu0el-none-none-elf t.ll -print-after-all -o /dev/null
$ llc -mtriple=cpu0el-none-none-elf t.ll -verify-machineinstrs -o t.s

# 実行されるパスの一覧
$ llc -mtriple=cpu0el-none-none-elf t.ll -debug-pass=Structure -o /dev/null

# C / Swift から LLVM IR を得る
$ clang --target=cpu0el-none-none-elf -O2 -S -emit-llvm t.c -o t.ll
$ swiftc -target cpu0el-none-none-elf -enable-experimental-feature Embedded -wmo -emit-ir t.swift -o t.ll

# TableGen の展開結果を見る
$ llvm-tblgen -I llvm/include -I llvm/lib/Target/Cpu0 llvm/lib/Target/Cpu0/Cpu0.td -print-records

# オブジェクトファイル／実行ファイルを調べる
$ llvm-objdump -d -r t.o           # 逆アセンブル + 再配置
$ llvm-readelf -S -s t.elf         # セクションとシンボル
$ llvm-nm -n t.elf                 # シンボルをアドレス順に

# シミュレータ
$ cpu0sim -t t.elf 2> trace.log    # トレースをファイルに
$ cpu0sim -b main t.elf            # main で止めて対話デバッグ
```

## 手本になる既存のバックエンド

`llvm/lib/Target/` の中で、規模が小さく読みやすいものです。

| バックエンド | 特徴 |
|---|---|
| `Lanai` | 小さく（約 6,000 行）、構成が素直。このプロジェクトの API の使い方は主にこれを参考にした |
| `MSP430` | 16 ビット CPU。小さい |
| `Sparc` | 32 ビット RISC。遅延スロットに有用な命令を移す最適化（`DelaySlotFiller.cpp`）や、条件コードの扱いの例 |
| `Mips` | Cpu0 の命令セットのモデル。規模は大きいが、`slt` + 分岐、`%hi`／`%lo`、`HI`／`LO` レジスタなどの扱いが参考になる |
| `RISCV` | 現在最も活発に開発されているバックエンド。新しい API の使い方の手本。規模は非常に大きい |
| `Xtensa`、`LoongArch` | 比較的最近追加された。「新しいターゲットを足すときに触る場所」を調べるのに便利 |

「新しいアーキテクチャの追加で触る既存ファイル」を調べるには、最近追加されたアーキテクチャ名で検索するのが早道です。

```console
$ grep -rIil xtensa llvm/include llvm/lib clang/lib lld/ELF | grep -v 'Target/Xtensa'
```

## 参考資料

- [Writing an LLVM Backend](https://llvm.org/docs/WritingAnLLVMBackend.html) … LLVM 公式。全体の流れ。内容はやや古い
- [The LLVM Target-Independent Code Generator](https://llvm.org/docs/CodeGenerator.html) … SelectionDAG、MachineInstr、レジスタ割り付けなどの概念
- [TableGen Overview](https://llvm.org/docs/TableGen/) … TableGen の言語仕様
- [Tutorial: Creating an LLVM Backend for the Cpu0 Architecture](https://jonathan2251.github.io/lbd/) … オリジナルの Cpu0 チュートリアル（`ref/lbd/` に取得済み）。対象の LLVM は古いが、位置独立コードや最適化パスなど、このプロジェクトが扱っていない話題が豊富
- [Embedded Swift](https://docs.swift.org/embedded/documentation/embedded) … Embedded Swift の公式ドキュメント
- `swift-project/swift/docs/` … Swift コンパイラの内部ドキュメント（SIL、ABI、呼出規約など）

## 発展課題

このプロジェクトでは省略した項目です。理解を深める題材になります。

| 課題 | 概要 |
|---|---|
| cpu032I 方式のコード生成 | `cmp` + `jeq`／`jlt` を使う。フラグレジスタ（`sw`）を命令選択とレジスタ割り付けでどう扱うかを学べる |
| 位置独立コード（PIC） | `gp` レジスタと GOT を使ったアドレス計算。動的リンクの仕組みを学べる |
| 末尾呼び出し最適化 | `jmp` での関数呼び出し。Swift の async の前提にもなる |
| 遅延スロットの活用 | 今は常に `nop` を入れている。分岐の前の命令を遅延スロットに移せば、コードが小さく速くなる |
| ビッグエンディアン版（`cpu0`） | バックエンドの対応は小さい（エンディアンの分岐を足すだけ）。ただし Swift 標準ライブラリ側に問題がある（[11 章](11-swift.md)） |
| 独自の最適化パス | 無駄な `jmp` の削除など（`BranchFolding` が何をしているかの理解につながる） |
| `llvm-readelf` などの表示の対応 | `Machine:` に名前を表示する、など |
| clang ドライバの対応 | `clang hello.c` だけでリンクまで行えるようにする（ToolChain の実装） |
| LLDB の対応 | シミュレータに GDB リモートプロトコルを実装し、LLDB からデバッグする |
| Swift の並行処理 | `swiftasync`、`swifttailcc`、`_Concurrency` モジュールのビルド |
