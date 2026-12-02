# 11. Swift を Cpu0 で動かす

ここまでで LLVM・clang・lld が Cpu0 に対応しました。最後に Swift コンパイラを対応させます。

先に結論を書くと、**Swift コンパイラ本体への変更は 10 行ほど**です。作業の大半は「Cpu0 入りの LLVM を使って Swift コンパイラをビルドすること」と「LLVM バックエンドが Swift の要求に応えられるようにしておくこと」でした。

## Swift コンパイラの構造と Cpu0 の関係

```
 Swift ソース
     │  構文解析・型検査                         ┐
     ▼                                           │
   SIL (Swift 中間言語)                          │ Swift コンパイラ
     │  SIL 最適化 (ジェネリクスの特殊化など)    │ (ターゲットにほぼ依存しない)
     ▼                                           │
   IRGen ── 内蔵の clang に問い合わせ ─────────► │  型のレイアウト、C の呼出規約、
     │                                           ┘  Swift の呼出規約 (SwiftABIInfo)
     ▼
  LLVM IR
     │  LLVM の最適化                            ┐
     ▼                                           │ LLVM
  Cpu0 バックエンド                              ┘ (これまでの章で作ったもの)
     ▼
  オブジェクトファイル (.o)
```

Swift コンパイラは LLVM と clang を**ライブラリとしてリンク**しています。つまり、Cpu0 入りの LLVM／clang とリンクし直すだけで、`swiftc -target cpu0el-none-none-elf` が Cpu0 のコードを出力できるようになります。

インストール済みの `swiftc` をそのまま使えないのは、それがリンクしている LLVM に Cpu0 バックエンドが入っていないからです。

## Embedded Swift

通常の Swift のプログラムは、大きなランタイムライブラリ（`libswiftCore`。型のメタデータ、動的キャスト、リフレクションなどを担当）を必要とします。これを新しい CPU に移植するのは大仕事です。

**Embedded Swift** は、マイコンなどの小さな環境向けの Swift のサブセットです。

- ジェネリクスを全てコンパイル時に特殊化する（実行時の型情報が不要になる）
- ランタイムライブラリをリンクしない。必要な関数（参照カウントなど）は、標準ライブラリの中に Swift で書かれており、使うプログラムの中に直接コンパイルされる
- 代わりに、実行時の型情報に強く依存する機能は使えない（リフレクション（`Mirror`）、並行処理の一部など）

このため、Embedded Swift のプログラムが外部に要求する関数はごくわずかです。`examples/swift/test.swift` のオブジェクトファイルの未定義シンボルを見ると、こうなっています。

```console
$ build/llvm/bin/llvm-nm -u test.o
```

| 分類 | シンボル | 提供元 |
|---|---|---|
| メモリ確保 | `posix_memalign`, `free` | `runtime/libc.c` |
| メモリ操作 | `memcpy`, `memset`, `memcmp` | `runtime/libc.c` |
| 出力 | `putchar` | `runtime/libc.c` |
| 異常終了 | `abort`, `exit` | `runtime/libc.c` |
| 乱数（ハッシュの種） | `arc4random_buf` | `runtime/libc.c` |
| 数学関数 | `ceil` | `runtime/libc.c` |
| スタック保護 | `__stack_chk_guard`, `__stack_chk_fail` | `runtime/libc.c` |
| 64 ビット演算・浮動小数点 | `__udivdi3`, `__ashldi3`, `__muldf3` など | compiler-rt（`libbuiltins.a`） |
| Unicode の表 | `_swift_stdlib_getNormData` など | `libswiftUnicodeDataTables.a`（Swift のビルドで生成） |

全て [10 章](10-runtime-simulator.md)で用意したものか、Swift のビルドが作ってくれるものです。

## Swift コンパイラへの変更

変更は 2 ファイルです（`patches/swift.patch`）。

### `lib/Basic/LangOptions.cpp`: アーキテクチャ名

```cpp
static const SupportedConditionalValue SupportedConditionalCompilationArches[] = {
  ...
  "avr",
  "cpu0",
};
```

```cpp
  case llvm::Triple::ArchType::cpu0el:
    addPlatformConditionValue(PlatformConditionKind::Arch, "cpu0");
    break;
```

Swift のソースで `#if arch(cpu0)` と書けるようにします（トリプルのアーキテクチャ名は `cpu0el` ですが、`#if` で使う名前は短い `cpu0` にしています）。

実は、OS が `none` のトリプルについては、LLVM が知っているアーキテクチャなら名前を自動的に受け入れる処理が元からあるので、この変更は必須ではありません。`#if arch(cpu0)` を警告なしで使えるようにするために入れています。

### `cmake/modules/SwiftSetIfArchBitness.cmake`: ビルドシステム

```cmake
     "${SIA_ARCH}" STREQUAL "riscv32" OR
     "${SIA_ARCH}" STREQUAL "cpu0el" OR
```

標準ライブラリをビルドするときに「このアーキテクチャは 32 ビットか 64 ビットか」を判定する関数です。知らないアーキテクチャだとエラーになるので足します。

### 変更が少なくて済む理由

Swift コンパイラがターゲットについて知る必要のある情報は、ほぼ全て LLVM と clang から取得されます。

| Swift が知りたいこと | 取得元 |
|---|---|
| ポインタのサイズ、エンディアン | `llvm::Triple`（[03 章](03-registering-target.md)） |
| 型のサイズとアラインメント | clang の `TargetInfo`（[09 章](09-clang-lld.md)） |
| C の関数の呼び出し方 | clang の `ABIInfo` |
| Swift の関数の呼び出し方 | clang の `SwiftABIInfo` |
| 機械語の生成 | LLVM のバックエンド |

## バックエンドが Swift のために用意したもの

Swift 側の変更が少ない代わりに、LLVM バックエンドと clang には Swift のための対応がいくつか入っています。これまでの章に分散しているので、ここでまとめます。

### 1. Swift の呼出規約（swiftcc）

Swift の関数は、LLVM IR では `swiftcc` という呼出規約が付きます。基本は C と同じですが、3 種類の特別な引数があります。

```llvm
define swiftcc i32 @method(i32 %x, ptr swiftself %self, ptr swifterror %err)
```

| 属性 | 意味 | Cpu0 での扱い |
|---|---|---|
| `swiftself` | メソッドの `self`、クロージャのコンテキスト | `s0` |
| `swifterror` | `throws` な関数のエラー | `s1` |
| `swiftasync` | async 関数のコンテキスト | 未対応 |

`Cpu0CallingConv.td` の次の 2 行が対応しています。

```tablegen
CCIfSwiftSelf<CCIfType<[i32], CCAssignToReg<[S0]>>>,
CCIfSwiftError<CCIfType<[i32], CCAssignToReg<[S1]>>>,
```

**swiftself** を専用レジスタにするのは、「`self` を取る関数」と「取らない関数」を同じ関数ポインタ型で呼べるようにするためです（普通の引数レジスタを使うと、`self` の有無で他の引数の位置がずれてしまいます）。

**swifterror** は少し特殊です。エラーは「呼ばれた側が専用レジスタに書いて返す」ので、`s1` は引数であると同時に戻り値でもあります。

```
# エラーを投げる関数
checkPositive:
	slti	$v0, $a0, 0
	beq	$v0, $zero, .LBB20_2
	nop
	addiu	$s1, $zero, 1        # エラーあり: s1 に 0 以外を入れる
.LBB20_2:
	addu	$v0, $a0, $zero
	ret	$lr
	nop

# 呼び出す側
callThrowing:
	...
	addu	$s1, $zero, $zero    # 呼ぶ前に s1 = 0 (エラーなし)
	jsub	checkPositive
	nop
	addiu	$v0, $zero, -1
	movz	$v0, $s0, $s1        # s1 == 0 (エラーなし) なら結果を採用
	...
```

エラーが無い通常の経路では、呼ばれた側は `s1` に触れません。これが `try` のコストを小さくしています。

`s1` は本来 callee-saved レジスタですが、swifterror を使う関数では「戻り値」になるので、保存対象から外す必要があります。`Cpu0RegisterInfo.cpp` で切り替えています。

```cpp
const MCPhysReg *
Cpu0RegisterInfo::getCalleeSavedRegs(const MachineFunction *MF) const {
  if (MF && usesSwiftError(*MF))
    return CSR_SwiftError_SaveList;    // s1 を含まない
  return CSR_SaveList;
}
```

必要な対応を全て並べると、次の 5 か所です。どれが欠けても動きません。

| 場所 | 内容 |
|---|---|
| `Cpu0ISelLowering.h` | `supportSwiftError()` が `true` を返す |
| `Cpu0CallingConv.td` | `CC_Cpu0` と `RetCC_Cpu0` の両方に `CCIfSwiftError` |
| `Cpu0CallingConv.td` | `CSR_SwiftError`（`s1` を除いた保存レジスタ一覧） |
| `Cpu0RegisterInfo.cpp` | swifterror を使う関数で一覧を切り替える |
| `clang/lib/CodeGen/Targets/Cpu0.cpp` | `SwiftABIInfo(CGT, /*SwiftErrorInRegister=*/true)` |

### 2. 4 ワードまでの戻り値

Swift は、4 ワードまでの構造体・タプル・列挙型をレジスタで直接返します（clang の `SwiftABIInfo` の既定の方針）。LLVM IR では次のような関数になります。

```llvm
define swiftcc { i32, i32, i32, i32 } @four()
```

Cpu0 の戻り値レジスタを `v0`, `v1`, `a0`, `a1` の 4 本にしているのはこのためです。5 ワード以上の場合は、`CanLowerReturn()` が `false` を返すことで、LLVM が自動的にメモリ経由に書き換えます。

### 3. アトミック操作

Swift の参照カウント（`swift_retain`／`swift_release`）は、アトミックな加減算（`atomicrmw`）を使います。Cpu0 にはアトミック命令が無いので、`Cpu0PassConfig::addIRPasses()` で `LowerAtomicPass` を追加し、普通の `load`／`store` に置き換えています（[06 章](06-codegen.md)）。

### 4. 再配置モデル

Swift コンパイラは、既定で位置独立コード（PIC）を要求します。Cpu0 バックエンドは絶対アドレスしか生成しないので、`Cpu0TargetMachine.cpp` で要求を無視して常に static として扱います。

```cpp
static Reloc::Model getEffectiveRelocModel(std::optional<Reloc::Model> RM) {
  return Reloc::Static;
}
```

### 5. 最適化レベルと命令選択

Swift の `-Onone` では、標準ライブラリ由来の関数の一部に `optnone` 属性が付きます。命令選択パスに最適化レベルを正しく渡していないと、`optnone` の関数を処理した後で LLVM の内部状態がおかしくなり、後続の関数のコンパイルが失敗します。

```cpp
Cpu0DAGToDAGISel(Cpu0TargetMachine &TM, CodeGenOptLevel OptLevel)
    : SelectionDAGISel(TM, OptLevel) {}     // ← OptLevel を渡す
```

C のコードだけを試していた段階では発覚しなかった問題です。回帰テスト `llvm/test/CodeGen/Cpu0/optnone.ll` で再発を防いでいます。

### 6. 大きな関数

Swift はジェネリクスの特殊化とインライン化で、1 つの関数が大きくなりがちです。特に `-Onone` では顕著です。`beq`／`bne` が届かなくなるので、`BranchRelaxation` パスが必要です（[08 章](08-instrinfo-branches.md)）。

遅延スロットの `nop` もサイズに数える必要があり、数え方が 1 か所でも食い違うと、大きな関数でだけコンパイラが落ちます。C の小さなテストでは表面化しにくい問題です。

## ビルド

```console
$ scripts/build-swift.sh
```

スクリプトの中身は、cmake の構成と ninja の実行です。要点は次の 4 つです。

```bash
# (1) 自分でビルドした Cpu0 入りの LLVM / clang を使う
-DLLVM_DIR="$LLVM_BUILD/lib/cmake/llvm"
-DClang_DIR="$LLVM_BUILD/lib/cmake/clang"

# (2) コンパイラのうち Swift で書かれた部分は、インストール済みの
#     Swift ツールチェーンでコンパイルする
-DBOOTSTRAPPING_MODE=HOSTTOOLS

# (3) Embedded Swift 標準ライブラリを Cpu0 向けにだけビルドする
-DSWIFT_SHOULD_BUILD_EMBEDDED_STDLIB=TRUE
-DSWIFT_SHOULD_BUILD_EMBEDDED_STDLIB_CROSS_COMPILING=TRUE
-DSWIFT_EMBEDDED_STDLIB_EXTRA_TARGET_TRIPLES=cpu0el-none-none-elf
-DSWIFT_EMBEDDED_STDLIB_BUILD_EXTRA_TARGET_TRIPLES_ONLY=TRUE
```

```console
# (4) 必要なターゲットだけをビルドする
$ ninja -C build/swift swift-frontend
$ ninja -C build/swift embedded-stdlib embedded-unicode embedded-volatile
```

Swift 公式のビルドスクリプト（`utils/build-script`）は、LLVM も含めて全てを自分でビルドし、macOS 用の標準ライブラリも作ります。ここでは「ビルド済みの LLVM を使い、コンパイラと Cpu0 用の標準ライブラリだけを作る」ために、cmake を直接呼んでいます。

生成物は次のとおりです。

| ファイル | 内容 |
|---|---|
| `build/swift/bin/swift-frontend` | コンパイラ本体。`swiftc` はこれへのシンボリックリンク |
| `build/swift/lib/swift/embedded/Swift.swiftmodule/cpu0el-none-none-elf.swiftmodule` | Embedded Swift 標準ライブラリ |
| `build/swift/lib/swift/embedded/cpu0el-none-none-elf/libswiftUnicodeDataTables.a` | 文字列処理用の Unicode の表 |
| `build/swift/lib/swift/embedded/_Volatile.swiftmodule/` | メモリマップド I/O 用のモジュール |

標準ライブラリが `.swiftmodule` だけで、`.a` が無いことに注目してください。Embedded Swift の標準ライブラリは、SIL（中間表現）の形でモジュールに入っており、使われた関数だけが利用側のプログラムの中にコンパイルされます。**つまり、標準ライブラリのコードは、利用側をコンパイルするたびに Cpu0 バックエンドを通ります。** 標準ライブラリのビルドが 1 分足らずで終わるのは、この時点では機械語を生成していないからです。

## コンパイルと実行

```console
$ scripts/cpu0-swiftc -o build/hello.elf examples/swift/hello.swift
$ sim/.build/release/cpu0sim build/hello.elf
Hello, Cpu0 from Swift!

$ scripts/cpu0-verilog -q build/hello.elf       # オリジナルの Verilog 実装でも同じ
Hello, Cpu0 from Swift!
```

`scripts/cpu0-swiftc` が行っているのは次の 2 つです。

```console
# 1. コンパイル
$ build/swift/bin/swiftc -target cpu0el-none-none-elf \
    -enable-experimental-feature Embedded -wmo -Osize \
    -c hello.swift -o hello.o

# 2. リンク (C のときと同じ。Unicode の表が加わるだけ)
$ build/llvm/bin/ld.lld -T runtime/cpu0.ld -o hello.elf \
    build/runtime/crt0.o hello.o \
    build/swift/lib/swift/embedded/cpu0el-none-none-elf/libswiftUnicodeDataTables.a \
    build/runtime/libc.a build/runtime/libbuiltins.a
```

| オプション | 意味 |
|---|---|
| `-target cpu0el-none-none-elf` | ターゲット。標準ライブラリは `Swift.swiftmodule/cpu0el-none-none-elf.swiftmodule` から自動的に探される |
| `-enable-experimental-feature Embedded` | Embedded Swift としてコンパイルする |
| `-wmo` | モジュール全体を一度にコンパイルする。Embedded Swift では必須 |
| `-Osize` | コードサイズ優先の最適化。`-O` や `-Onone` も使える |

`warning: using (deprecated) legacy driver` という警告が出ますが、これは新しいドライバ（swift-driver、別リポジトリ）をビルドしていないためで、無害です。`cpu0-swiftc` はこの警告を取り除いています。

コードサイズの目安です。

```console
$ build/llvm/bin/llvm-size hello_c.elf hello_swift.elf
   text	   data	    bss	    dec	    hex	filename
  11672	      8	      8	  11688	   2da8	hello_c.elf        (examples/c/hello.c)
  16438	     24	     24	  16486	   4066	hello_swift.elf    (examples/swift/hello.swift)
```

## 途中の段階を見る

Swift のコードが Cpu0 の命令になるまでの各段階を出力できます。

```console
$ SWIFTC="build/swift/bin/swiftc -target cpu0el-none-none-elf \
    -enable-experimental-feature Embedded -wmo -Osize -parse-as-library -module-name abi"

$ $SWIFTC -emit-sil       examples/swift/abi.swift -o -    # SIL (Swift の中間言語)
$ $SWIFTC -emit-ir        examples/swift/abi.swift -o -    # LLVM IR
$ $SWIFTC -emit-assembly  examples/swift/abi.swift -o -    # Cpu0 のアセンブリ
```

`-emit-ir` で得た LLVM IR は、`llc` に渡して続きを追えます。バックエンドの問題を調べるときは、Swift コンパイラ全体を動かすより `llc` 単体のほうがずっと扱いやすくなります。

```console
$ $SWIFTC -emit-ir examples/swift/abi.swift -o abi.ll
$ build/llvm/bin/llc abi.ll -debug-only=isel -o /dev/null      # 命令選択を追う
$ build/llvm/bin/llc abi.ll -print-after-all -o /dev/null      # 全パスの結果を見る
```

### 例: Swift の機能と Cpu0 の命令

`examples/swift/abi.swift` をコンパイルした結果から、いくつか抜粋します。シンボル名（`$e3abi3addyS2i_SitF` など）は Swift の名前修飾です。`xcrun swift-demangle` で元の名前に戻せます。

```console
$ echo '$e3abi3addyS2i_SitF' | xcrun swift-demangle
abi.add(Swift.Int, Swift.Int) -> Swift.Int
```

**ただの関数**: C と同じです。

```swift
public func add(_ a: Int, _ b: Int) -> Int { a &+ b }
```
```
$e3abi3addyS2i_SitF:
	addu	$v0, $a1, $a0
	ret	$lr
	nop
```

**オーバーフロー検査**: Swift の `+` は、オーバーフローすると異常終了します。

```swift
public func checkedAdd(_ a: Int, _ b: Int) -> Int { a + b }
```
```
$e3abi10checkedAddyS2i_SitF:
	addiu	$sp, $sp, -8
	st	$lr, 4($sp)
	addu	$v0, $a0, $a1           # 加算
	slt	$v1, $v0, $a0           # 結果 < a ?
	slti	$a0, $a1, 0             # b < 0 ?
	xor	$v1, $a0, $v1           # 2 つが食い違えばオーバーフロー
	bne	$v1, $zero, .LBB1_2
	nop
	ld	$lr, 4($sp)
	addiu	$sp, $sp, 8
	ret	$lr
	nop
.LBB1_2:
	jsub	abort                   # トラップ
	nop
```

LLVM IR の `llvm.sadd.with.overflow` は、Cpu0 では専用の命令が無いので、LLVM が比較命令の組み合わせに展開しています。トラップ（`llvm.trap`）は `abort()` の呼び出しになります。

**2 ワードの構造体を返す**: `v0` と `v1` で返ります。

```swift
public func makePair(_ x: Int) -> Pair { Pair(first: x, second: x &* 2) }
```
```
$e3abi8makePairyAA0C0VSiF:
	shl	$v1, $a0, 1             # second = x * 2
	addu	$v0, $a0, $zero         # first = x
	ret	$lr
	nop
```

**メソッド**: `self` は `s0` です。オブジェクトの先頭 8 バイトはヘッダ（メタデータへのポインタと参照カウント）なので、最初のプロパティはオフセット 8 にあります。

```swift
public final class Counter {
    var value: Int = 0
    public func increment(by n: Int) -> Int { value &+= n; return value }
}
```
```
$e3abi7CounterC9increment2byS2i_tF:
	ld	$v0, 8($s0)             # self.value
	addu	$v0, $v0, $a0
	st	$v0, 8($s0)
	ret	$lr
	nop
```

## C との相互呼び出し

`examples/swift/interop/` は、Swift から C の関数を呼び、C から Swift の関数を呼ぶ例です。

```console
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 \
    -isystem runtime/include -c examples/swift/interop/support.c -o support.o
$ scripts/cpu0-swiftc -import-bridging-header examples/swift/interop/bridge.h \
    -o build/interop.elf examples/swift/interop/main.swift support.o
$ sim/.build/release/cpu0sim build/interop.elf
dot = 39
mul64 = 10000000000
callback = 50
0xcafef00d
```

`-import-bridging-header` で渡したヘッダは、Swift コンパイラに内蔵された clang が **Cpu0 向けとして**解釈します。ここで [09 章](09-clang-lld.md)の `Cpu0TargetInfo` が使われ、構造体のレイアウトや引数の渡し方が C コンパイラと一致します。

## 動作確認

```console
$ scripts/run-tests.sh
...
== Swift
PASS  examples/swift/test.swift -Onone (ビルド)
PASS  examples/swift/test.swift -Onone [cpu0sim]
PASS  examples/swift/test.swift -Onone [verilog]
PASS  examples/swift/test.swift -O (ビルド)
PASS  examples/swift/test.swift -O [cpu0sim]
PASS  examples/swift/test.swift -O [verilog]
...
```

各テストは、cpu0sim とオリジナルの Verilog 実装の両方で実行し、出力が一致することを確認します。

`examples/swift/test.swift` は、次の機能を実際に実行して確認します。

- 整数演算（8〜64 ビット、オーバーフロー検出）、浮動小数点
- 構造体、タプル、オプショナル
- クラス（継承、動的ディスパッチ、参照カウント、`deinit`、`as?`）
- 列挙型（付属値、`indirect`）
- プロトコル、ジェネリクス
- エラー処理（型付き `throws` と、型を指定しない `throws`）
- 存在型（`any P`）、`Any` へのキャスト
- クロージャ（キャプチャ）
- `Array`、`Dictionary`、`Set`、高階関数
- `String`（連結、文字列補間、UTF-8 ビュー）、浮動小数点数の文字列化

## 制限

| 項目 | 状況 |
|---|---|
| 並行処理（`async`／`await`、`Task`） | 未対応。`_Concurrency` モジュールをビルドしていない。バックエンドも `swiftasync` と末尾呼び出し（`musttail`）に未対応 |
| `Int128`／`UInt128` の除算・剰余 | 未対応（リンク時に `undefined symbol: __divti3`）。compiler-rt の 128 ビット用関数は 64 ビット環境でしかビルドされない。加減乗算は動く |
| リフレクション（`Mirror`）など | Embedded Swift の仕様上、使えない |
| マルチスレッド | 未対応。アトミック操作を通常の読み書きに置き換えている |

### 補足: ビッグエンディアンを扱わない理由

オリジナルの Cpu0 にはビッグエンディアン版（`cpu0`）もありますが、このプロジェクトはリトルエンディアン版（`cpu0el`）だけを実装しています。理由の 1 つは Swift 側にあります。

Embedded Swift が公式にサポートしているターゲットは全てリトルエンディアンで、標準ライブラリにはリトルエンディアンを前提にしたコードが含まれています。たとえば浮動小数点数を文字列にする処理（`stdlib/public/core/FloatingPointToString.swift`）は、数字を 8 桁ずつ 1 つの `UInt64` に詰めてメモリに書き込む最適化をしており、ソースにもそう書かれています。

```swift
    // Write out exactly 8 digits, assuming little-endian.
    let chars = _intToEightDigits(d12345678)
    unsafe buffer.storeBytes(
```

実際にビッグエンディアン版のバックエンドを作って試したところ、整数や浮動小数点の演算は正しく動くものの、`print(1.5)` が `0.0`、`print(3.14159)` が `1.41300` になりました。バックエンドではなく標準ライブラリ側の制約なので、ビッグエンディアンを支えるには Swift 本体の修正が必要になります。

## つまずきやすい点

実際に移植する過程で出会った問題と、その原因です。

| 症状 | 原因と対処 |
|---|---|
| `Swift ABI info has not been initialized` で落ちる | clang の `TargetCodeGenInfo` で `SwiftInfo` を設定していない |
| `Cpu0 backend does not support position-independent code` | Swift が既定で PIC を要求する。バックエンドで static に固定する |
| `Cannot select: ... AtomicLoad`／`atomicrmw` | アトミック操作を下ろすパス（`LowerAtomicPass`）が無い |
| `-Onone` のときだけ `eliminateFrameIndex` で落ちる | 命令選択パスに最適化レベルを渡していない |
| リンク時に `undefined symbol: ceil` | `Dictionary` の容量計算が使う。libc に足す |
| リンク時に `undefined symbol: _swift_stdlib_getNormData` | `libswiftUnicodeDataTables.a` をリンクしていない |
| `error: expressions are not allowed at the top level` | `-parse-as-library` を付けているのにトップレベルにコードがある |
| ビルド時に `cannot find 'swiftCompilerLexRegexLiteral'` | `swift-experimental-string-processing` のソースが無い |

## 手で書くときのヒント

- Swift に取りかかる前に、C のテスト（`examples/c/test.c`）が全て通る状態にしておくことを強く勧めます。Swift が生成する LLVM IR は C よりずっと複雑で、バックエンドの基本的なバグと Swift 固有の問題が混ざると切り分けが難しくなります。
- バックエンドの問題は、`swiftc -emit-ir`（または `-emit-bc`）で LLVM IR を取り出し、`llc` で再現させると調べやすくなります。関数を 1 つだけ取り出すには `llvm-extract -func=...` が使えます。
- Swift コンパイラのビルドは時間がかかりますが、バックエンドだけを変更した場合は `ninja -C build/llvm` の後に `ninja -C build/swift swift-frontend` を実行すれば、再リンクだけで済みます（1〜2 分）。
