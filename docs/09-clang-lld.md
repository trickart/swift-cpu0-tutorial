# 09. clang と lld の対応

LLVM のバックエンドができると `llc` で LLVM IR をコンパイルできますが、実際にプログラムを動かすには、あと 2 つ必要です。

- **clang**: C のソースから、Cpu0 向けの LLVM IR を作る
- **lld**: オブジェクトファイルをリンクして実行ファイルを作る

Swift コンパイラは clang をライブラリとして内蔵しており（C の関数を呼ぶ、型のレイアウトを決める、などに使う）、**clang が知らないターゲットは Swift でも使えません**。Swift のために clang の対応が必須になるのはこのためです。

どちらも変更量はわずかです。

| | 新規ファイル | 既存ファイルの変更 |
|---|---|---|
| clang | `clang/lib/Basic/Targets/Cpu0.{h,cpp}`、`clang/lib/CodeGen/Targets/Cpu0.cpp` | 登録のための数行 × 6 ファイル |
| lld | `lld/ELF/Arch/Cpu0.cpp` | 登録のための数行 × 6 ファイル |

## clang

clang に教えることは 2 つあります。

1. **C 言語から見たターゲットの性質**（`TargetInfo`）: 型のサイズ、定義済みマクロなど
2. **C の呼出規約**（`ABIInfo`）: 引数・戻り値を LLVM IR でどう表すか

### TargetInfo: `clang/lib/Basic/Targets/Cpu0.h`

```cpp
class Cpu0TargetInfo : public TargetInfo {
public:
  Cpu0TargetInfo(const llvm::Triple &Triple, const TargetOptions &)
      : TargetInfo(Triple) {
    // LLVM 側 (Cpu0TargetMachine.cpp の computeDataLayout) と
    // 完全に同じ文字列でなければならない。
    resetDataLayout("e-m:e-p:32:32-i8:8:32-i16:16:32-i64:64-n32-S64");

    SizeType = UnsignedInt;
    PtrDiffType = SignedInt;
    IntPtrType = SignedInt;

    MaxAtomicPromoteWidth = MaxAtomicInlineWidth = 64;
  }
  ...
};
```

`TargetInfo` の既定値は「32 ビット環境」（`int`／`long`／ポインタが 32 ビット、`long long` が 64 ビット）なので、変えたいところだけを設定します。

主な仮想関数は次のとおりです。

| 関数 | 内容 |
|---|---|
| `getTargetDefines()` | 定義済みマクロ。`__cpu0__` などを定義 |
| `getBuiltinVaListKind()` | `va_list` の型。単なるポインタ（`VoidPtrBuiltinVaList`） |
| `getGCCRegNames()` | インラインアセンブリで使えるレジスタ名 |
| `validateAsmConstraint()` | インラインアセンブリの制約文字（`"r"` など） |
| `checkCallingConvention()` | 受け付ける呼出規約 |

#### Swift のために必要な 1 行

```cpp
CallingConvCheckResult checkCallingConvention(CallingConv CC) const override {
  switch (CC) {
  case CC_C:
  case CC_Swift:
    return CCCR_OK;
  default:
    return CCCR_Warning;
  }
}
```

`CC_Swift` を受け付けるようにします。これが無いと、Swift コンパイラが内部で作る `swiftcall` 属性付きの関数型が拒否されます。

#### 登録

`clang/lib/Basic/Targets.cpp` の `AllocateTarget()` に足します。

```cpp
  case llvm::Triple::cpu0el:
    return std::make_unique<Cpu0TargetInfo>(Triple, Opts);
```

**確認**: 登録まで済ませて clang をビルドすると、`TargetInfo` の内容を確かめられます。登録されていないトリプルは `unknown target triple` というエラーになるので、まず空の入力が何も言われずに通ることを見ます（`el` の付かない `cpu0` は clang が知らない名前なので、エラーになる例として比較に使えます）。

```console
$ scripts/build-llvm.sh clang
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -x c -fsyntax-only /dev/null
$ build/llvm/bin/clang --target=cpu0-none-none-elf -x c -fsyntax-only /dev/null
error: unknown target triple 'cpu0-none-none-elf'
```

定義済みマクロと型のサイズは、マクロの一覧で確かめます。`getTargetDefines()` で定義した 3 つと、`SizeType` に設定した型が出ていれば正しく伝わっています。

```console
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -dM -E - < /dev/null \
    | grep -E 'cpu0|CPU0|__SIZE_TYPE__|__SIZEOF_(LONG|LONG_LONG|POINTER)__ '
#define __CPU0EL__ 1
#define __CPU0__ 1
#define __SIZEOF_LONG_LONG__ 8
#define __SIZEOF_LONG__ 4
#define __SIZEOF_POINTER__ 4
#define __SIZE_TYPE__ unsigned int
#define __cpu0__ 1
```

データレイアウトは、clang が出力する IR の先頭に書かれます。LLVM 側と一致しているかは、オブジェクトファイルまでコンパイルしてみれば分かります（食い違っていると、章末のヒントにあるエラーになります）。何も表示されなければ一致しています。

```console
$ echo 'int x;' | build/llvm/bin/clang --target=cpu0el-none-none-elf -x c - -S -emit-llvm -o - \
    | grep 'target datalayout'
target datalayout = "e-m:e-p:32:32-i8:8:32-i16:16:32-i64:64-n32-S64"
$ echo 'int x;' | build/llvm/bin/clang --target=cpu0el-none-none-elf -x c - -c -o /dev/null
```

`checkCallingConvention()` は、C から `swiftcall` 属性を使って確かめられます。IR に `swiftcc` が付いていれば、`CC_Swift` が受け付けられています。

```console
$ cat t.c
__attribute__((swiftcall)) int f(int a);
int g(int a) { return f(a); }
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -O2 -S -emit-llvm t.c -o - | grep swiftcc
  %call = tail call swiftcc i32 @f(i32 noundef %a) #2
declare dso_local swiftcc i32 @f(i32 noundef) local_unnamed_addr #1
```

`CCCR_Warning` を返した呼出規約は、次のように警告が出て無視されます。

```console
$ echo '__attribute__((stdcall)) int f(int a);' \
    | build/llvm/bin/clang --target=cpu0el-none-none-elf -x c - -fsyntax-only
<stdin>:1:16: warning: 'stdcall' calling convention is not supported for this target [-Wignored-attributes]
    1 | __attribute__((stdcall)) int f(int a);
      |                ^
1 warning generated.
```

### ABIInfo: `clang/lib/CodeGen/Targets/Cpu0.cpp`

```cpp
class Cpu0TargetCodeGenInfo : public TargetCodeGenInfo {
public:
  Cpu0TargetCodeGenInfo(CodeGenTypes &CGT)
      : TargetCodeGenInfo(std::make_unique<DefaultABIInfo>(CGT)) {
    SwiftInfo =
        std::make_unique<SwiftABIInfo>(CGT, /*SwiftErrorInRegister=*/true);
  }
};
```

C の関数の引数・戻り値を LLVM IR のどういう形にするかは、バックエンドではなく clang が決めます。たとえば「構造体を値渡しする」とき、(a) フィールドごとにばらしてレジスタで渡す、(b) メモリに置いてポインタを渡す、などの選択肢があり、ABI ごとに異なります。

Cpu0 は特別な規則を持たないので、既定の実装 `DefaultABIInfo` をそのまま使います。

| C の型 | LLVM IR での表現 |
|---|---|
| `int`、ポインタ、`long long`、`double` など | そのまま（`i32`、`ptr`、`i64`、`double`） |
| `char`、`short` | `signext`／`zeroext` 属性付きの `i8`／`i16` |
| 構造体の引数 | `byval` 属性付きのポインタ |
| 構造体の戻り値 | `sret` 属性付きのポインタ引数 |

`byval` や `sret` をどう機械語にするかは、バックエンドの `LowerCall()` などの仕事です（[07 章](07-calling-convention-frame.md)）。

#### SwiftABIInfo

`SwiftInfo` は、Swift コンパイラが Swift の呼出規約を決めるときに参照する情報です。**これを設定しないと、Swift コンパイラがアサーションで落ちます**（`Swift ABI info has not been initialized`）。

`SwiftErrorInRegister = true` は「エラーを専用レジスタで返す」という指定です。LLVM 側では、`Cpu0TargetLowering::supportSwiftError()` が `true` を返すことと、`Cpu0CallingConv.td` の `CCIfSwiftError` が対応します。この 3 か所は揃っている必要があります。

既定の `SwiftABIInfo` は「4 ワードまでの値はレジスタで直接受け渡す」という方針です。Cpu0 の戻り値レジスタを 4 本（`v0`, `v1`, `a0`, `a1`）にしたのは、これに合わせるためです。

#### 登録

`clang/lib/CodeGen/CodeGenModule.cpp` の `createTargetCodeGenInfo()` に足し、`clang/lib/CodeGen/TargetInfo.h` に宣言を足します。

```cpp
  case llvm::Triple::cpu0el:
    return createCpu0TargetCodeGenInfo(CGM);
```

**確認**: C の ABI は、構造体を受け渡しする関数の宣言を IR にして、上の表と見比べます。構造体の戻り値が `sret`、構造体の引数が `byval`、`char` が `signext` 付きの `i8`、`long long` が `i64` になっています。

```console
$ scripts/build-llvm.sh clang
$ cat t.c
struct P { int x, y, z; };
struct P f(struct P p, char c, long long l);
struct P g(struct P p) { return f(p, 1, 2); }
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -S -emit-llvm t.c -o - | grep declare
declare dso_local void @f(ptr dead_on_unwind writable sret(%struct.P) align 4, ptr noundef byval(%struct.P) align 4, i8 noundef signext, i64 noundef) #1
```

`SwiftABIInfo` も、C の `swiftcall` 属性で確かめられます。4 ワードの構造体は直接（`{ i32, i32, i32, i32 }`）返され、5 ワードになると `sret` になること、エラーの引数に `swifterror` 属性が付くことを見ます。

```console
$ cat t.c
struct Q { int a, b, c, d; };
struct R { int a, b, c, d, e; };
__attribute__((swiftcall)) struct Q q(void);
__attribute__((swiftcall)) struct R r(void);
__attribute__((swiftcall)) int e(__attribute__((swift_context)) void *self,
                                 __attribute__((swift_error_result)) void **err);
void use(void) { void *err = 0; q(); r(); e(0, &err); }
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -S -emit-llvm t.c -o - | grep declare
declare dso_local swiftcc { i32, i32, i32, i32 } @q() #1
declare dso_local swiftcc void @r(ptr dead_on_unwind writable sret(%struct.R) align 4) #1
declare dso_local swiftcc i32 @e(ptr noundef swiftself, ptr noundef swifterror) #1
```

### ドライバ: フレームポインタの既定値

`clang/lib/Driver/ToolChains/CommonArgs.cpp` の `useFramePointerForTargetByDefault()` に Cpu0 を足して、既定でフレームポインタを使わないようにしています。レジスタが少ない Cpu0 では、`fp` を汎用レジスタとして使えるほうが有利だからです。

**確認**: `-###` を付けると、ドライバがコンパイラ本体（`clang -cc1`）に渡すオプションを表示できます。`-mframe-pointer=none` になっていれば、既定でフレームポインタを使いません。

```console
$ scripts/build-llvm.sh clang
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -c examples/c/hello.c '-###' 2>&1 \
    | grep -o -e '-mframe-pointer=[a-z-]*'
-mframe-pointer=none
```

なお、clang のドライバにはリンクの対応（Cpu0 用の ToolChain）を入れていません。`clang -c` でオブジェクトファイルまで作り、リンクは `ld.lld` を直接呼びます（`scripts/cpu0-cc` がこれを行います）。

## lld

リンカの仕事は、複数のオブジェクトファイルを 1 つにまとめ、**再配置を解決する**ことです。再配置の計算方法と書き込み方は CPU ごとに違うので、ターゲットごとのコードが必要です。

### `lld/ELF/Arch/Cpu0.cpp`

実装するのは 2 つの関数だけです。

```cpp
// 再配置の種類ごとに、値の計算方法を返す。
//   R_ABS : S + A        (絶対アドレス)
//   R_PC  : S + A - P    (PC 相対)
RelExpr Cpu0::getRelExpr(RelType type, const Symbol &s,
                         const uint8_t *loc) const {
  switch (type) {
  case R_CPU0_32:
  case R_CPU0_HI16:
  case R_CPU0_LO16:
    return R_ABS;
  case R_CPU0_PC16:
  case R_CPU0_PC24:
  case R_CPU0_PC32:
    return R_PC;
  ...
  }
}
```

`getRelExpr()` は「値をどう計算するか」を返します。`R_ABS` や `R_PC` は lld が用意している計算方法の名前です（ELF の再配置型 `R_CPU0_*` とは別物なので注意）。

```cpp
// getRelExpr() に従って計算済みの値 val を、loc の位置に書き込む。
void Cpu0::relocate(uint8_t *loc, const Relocation &rel, uint64_t val) const {
  switch (rel.type) {
  case R_CPU0_32:
  case R_CPU0_PC32:
    write32(ctx, loc, val);
    break;
  case R_CPU0_HI16:
    write32(ctx, loc, (read32(ctx, loc) & 0xffff0000) | ((val >> 16) & 0xffff));
    break;
  case R_CPU0_LO16:
    write32(ctx, loc, (read32(ctx, loc) & 0xffff0000) | (val & 0xffff));
    break;
  case R_CPU0_PC16: {
    // beq/bne: 次の命令 (P + 4) からの相対オフセット
    int64_t off = (int64_t)val - 4;
    checkInt(ctx, loc, off, 16, rel);
    write32(ctx, loc, (read32(ctx, loc) & 0xffff0000) | (off & 0xffff));
    break;
  }
  ...
  }
}
```

`relocate()` は「計算済みの値を、命令のどのビットに書き込むか」を実装します。

- `read32`／`write32` は、出力ファイルのエンディアン（ここではリトルエンディアン）に従って読み書きする lld の補助関数です。
- `checkInt(..., 16, ...)` は、値が 16 ビットに収まらなければ `relocation R_CPU0_PC16 out of range` というエラーを出します。
- `- 4` は「PC 相対の基準は次の命令」という Cpu0 の仕様です（アセンブラの `Cpu0AsmBackend::applyFixup()` にも同じ補正があります）。

### 登録

| ファイル | 内容 |
|---|---|
| `lld/ELF/Target.cpp`／`Target.h` | `EM_CPU0` のとき `setCpu0TargetInfo()` を呼ぶ |
| `lld/ELF/CMakeLists.txt` | ソースファイルの追加 |
| `lld/ELF/Driver.cpp` | `-m elf32lcpu0` |
| `lld/ELF/ScriptParser.cpp` | リンカスクリプトの `OUTPUT_FORMAT` |
| `lld/ELF/InputFiles.cpp` | LTO 用（ビットコードのトリプル → 機種番号） |

lld は、入力されたオブジェクトファイルの `e_machine` を見てターゲットを決めるので、`-m` オプションは普段は不要です。

**確認**: 6 種類の再配置を全て含む小さなアセンブリを用意し、配置するアドレスを指定してリンクすると、`relocate()` が書き込んだ値を手計算と突き合わせられます。ランタイムもリンカスクリプトも要りません。

```console
$ scripts/build-llvm.sh lld llvm-mc llvm-objdump llvm-readelf
$ cat t.s
        .text
        .globl  _start
_start: lui     $v0, %hi(tbl)
        ori     $v0, $v0, %lo(tbl)
        beq     $v0, $zero, far
        nop
        jsub    far
        nop

        .section .far, "ax", @progbits
        .globl  far
far:    ret     $lr
        nop

        .data
        .globl  tbl
tbl:    .long   far
        .long   far - .
$ build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj t.s -o t.o
$ build/llvm/bin/llvm-readelf -r t.o

Relocation section '.rela.text' at offset 0x9c contains 4 entries:
 Offset     Info    Type                Sym. Value  Symbol's Name + Addend
00000000  00000205 R_CPU0_HI16            00000000   tbl + 0
00000004  00000206 R_CPU0_LO16            00000000   tbl + 0
00000008  0000030a R_CPU0_PC16            00000000   far + 0
00000010  0000030d R_CPU0_PC24            00000000   far + 0

Relocation section '.rela.data' at offset 0xcc contains 2 entries:
 Offset     Info    Type                Sym. Value  Symbol's Name + Addend
00000000  00000302 R_CPU0_32              00000000   far + 0
00000004  000003f8 R_CPU0_PC32            00000000   far + 0
```

`.text` を 0 番地、`far` を `0x100`、`tbl` を `0x12340` に置いてリンクします。エラーなくリンクできれば、`Target.cpp` への登録と `getRelExpr()` は通っています。

```console
$ build/llvm/bin/ld.lld --image-base=0 -Ttext=0 --section-start=.far=0x100 -Tdata=0x12340 \
    t.o -o t.elf
$ build/llvm/bin/llvm-objdump -d -j .text t.elf
       0: 01 00 20 0f  	lui	$v0, 1
       4: 40 23 22 0d  	ori	$v0, $v0, 9024
       8: f4 00 20 37  	beq	$v0, $zero, 244 <far>
       c: 00 00 00 00  	nop
      10: ec 00 00 3b  	jsub	236 <far>
      14: 00 00 00 00  	nop
$ build/llvm/bin/llvm-objdump -s -j .data t.elf
 12340 00010000 bcddfeff                    ........
```

（出力は関係する行だけを抜粋しています。）

| 再配置 | 期待する値 | 結果 |
|---|---|---|
| `R_CPU0_HI16` | `0x12340` の上位 16 ビット = 1 | `lui $v0, 1` |
| `R_CPU0_LO16` | `0x12340` の下位 16 ビット = `0x2340`（9024） | `ori $v0, $v0, 9024` |
| `R_CPU0_PC16` | `0x100 - (0x8 + 4)` = 244 | `beq ..., 244` |
| `R_CPU0_PC24` | `0x100 - (0x10 + 4)` = 236 | `jsub 236` |
| `R_CPU0_32` | `0x00000100` | `00010000`（リトルエンディアン） |
| `R_CPU0_PC32` | `0x100 - 0x12344` = `0xfffeddbc` | `bcddfeff` |

`checkInt()` は、`far` を `beq` の届かない場所に置くと確かめられます。

```console
$ build/llvm/bin/ld.lld --image-base=0 -Ttext=0 --section-start=.far=0x10000 -Tdata=0x12340 \
    t.o -o t.elf
ld.lld: error: t.o:(.text+0x8): relocation R_CPU0_PC16 out of range: 65524 is not in [-32768, 32767]; references 'far'
>>> defined in t.o
```

`Driver.cpp` への登録は、`-m elf32lcpu0` を付けても同じようにリンクできることで確かめます（登録されていない名前は `unknown emulation` というエラーになります）。

```console
$ build/llvm/bin/ld.lld -m elf32lcpu0 --image-base=0 -Ttext=0 --section-start=.far=0x100 \
    -Tdata=0x12340 t.o -o t.elf
```

## まとめて確認する

個々の節の確認が済んだら、C のプログラムをコンパイルしてリンクするところまでを通します。

```console
# C → オブジェクトファイル
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 \
    -isystem runtime/include -c examples/c/hello.c -o hello.o

# リンク (再配置が解決される)
$ build/llvm/bin/ld.lld -T runtime/cpu0.ld -o hello.elf \
    build/runtime/crt0.o hello.o build/runtime/libc.a build/runtime/libbuiltins.a

# リンク前後を見比べる
$ build/llvm/bin/llvm-objdump -d -r hello.o      # 再配置あり、アドレスは 0 始まり
$ build/llvm/bin/llvm-objdump -d hello.elf       # 再配置なし、アドレス確定済み
```

リンク前後で `main` を見比べると、再配置がどう解決されたかが分かります。

```
# hello.o (リンク前)
00000000 <main>:
       0: f8 ff dd 09  	addiu	$sp, $sp, -8
       4: 04 00 ed 02  	st	$lr, 4($sp)
       8: 00 00 20 0f  	lui	$v0, 0
			00000008:  R_CPU0_HI16	.rodata.str1.1
       c: 00 00 42 0d  	ori	$a0, $v0, 0
			0000000c:  R_CPU0_LO16	.rodata.str1.1
      10: 00 00 00 3b  	jsub	0 <main+0x14>
			00000010:  R_CPU0_PC24	puts
      14: 00 00 00 00  	nop

# hello.elf (リンク後)
0000006c <main>:
      6c: f8 ff dd 09  	addiu	$sp, $sp, -8
      70: 04 00 ed 02  	st	$lr, 4($sp)
      74: 00 00 20 0f  	lui	$v0, 0
      78: 2b 2d 42 0d  	ori	$a0, $v0, 11563
      7c: 40 00 00 3b  	jsub	64 <puts>
      80: 00 00 00 00  	nop
```

- 文字列のアドレスが `0x2d2b`（11563）に決まり、`ori` の即値に下位 16 ビットが入りました。上位 16 ビットは 0 なので、`lui` の即値は 0 のままです。
- `jsub` のオフセットが 64 になりました。`puts` は `0xc0` にあり、`jsub` の次の命令（`0x80`）から数えて 64 バイト先です。

## 手で書くときのヒント

- clang の `TargetInfo` は、`clang/lib/Basic/Targets/Lanai.h` や `MSP430.h` のような小さな実装を手本にすると書きやすいです。
- データレイアウト文字列の不一致は、次のようなエラーで分かります。

  ```
  error: backend data layout '...' does not match expected target description '...'
  ```
- lld は、再配置の種類を 1 つずつ足していけます。未対応の再配置に出会うと `unknown relocation (99) against symbol ...` というエラーが出るので（`getRelExpr()` の `default`。括弧の中は再配置の番号）、そのたびに足す進め方で構いません。`getRelExpr()` にだけ足して `relocate()` に足し忘れた場合は、`unrecognized relocation` というエラーになります。
- `R_CPU0_PC32` は、C のコードではまず出てきませんが、Swift のメタデータやデバッグ情報が「相対アドレス」を使うときに必要になります。
