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

### ドライバ: フレームポインタの既定値

`clang/lib/Driver/ToolChains/CommonArgs.cpp` の `useFramePointerForTargetByDefault()` に Cpu0 を足して、既定でフレームポインタを使わないようにしています。レジスタが少ない Cpu0 では、`fp` を汎用レジスタとして使えるほうが有利だからです。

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

## 確認

```console
# C → オブジェクトファイル
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -ffreestanding -O2 \
    -isystem runtime/include -c examples/c/hello.c -o hello.o

# 定義済みマクロの確認
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -dM -E - < /dev/null | grep -i cpu0
#define __CPU0EL__ 1
#define __CPU0__ 1
#define __cpu0__ 1

# 型のサイズの確認
$ echo 'int a[sizeof(long)]; int b[sizeof(long long)]; int c[sizeof(void*)];' | \
    build/llvm/bin/clang --target=cpu0el-none-none-elf -x c - -S -emit-llvm -o - | grep '^@'
@a = dso_local global [4 x i32] zeroinitializer, align 4
@b = dso_local global [8 x i32] zeroinitializer, align 4
@c = dso_local global [4 x i32] zeroinitializer, align 4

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
- lld は、再配置の種類を 1 つずつ足していけます。未対応の再配置に出会うと `unrecognized relocation` というエラーが出るので、そのたびに足す進め方で構いません。
- `R_CPU0_PC32` は、C のコードではまず出てきませんが、Swift のメタデータやデバッグ情報が「相対アドレス」を使うときに必要になります。
