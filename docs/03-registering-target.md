# 03. LLVM にターゲットを登録する

最初のステップは、LLVM 全体に「cpu0 というアーキテクチャが存在する」と教えることです。ここで触るのは**既存のファイル**だけで、バックエンド本体（`llvm/lib/Target/Cpu0/`）はまだ出てきません。

変更は 5 種類あります。

| 何を教えるか | 主なファイル |
|---|---|
| トリプルの名前 `cpu0el` | `llvm/include/llvm/TargetParser/Triple.h`, `llvm/lib/TargetParser/Triple.cpp` |
| ELF の機種番号と再配置の種類 | `llvm/include/llvm/BinaryFormat/ELF.h`, `ELFRelocs/Cpu0.def` ほか |
| ビルド対象のターゲット一覧 | `llvm/CMakeLists.txt` |
| バックエンド本体の入口 | `llvm/lib/Target/Cpu0/TargetInfo/` |

実際の差分は `patches/llvm-project.patch` にあります。`git -C swift-project/llvm-project diff` でも見られます。

## 1. トリプル

LLVM はコンパイル対象を `アーキテクチャ-ベンダ-OS-環境` という「トリプル」で表します。このプロジェクトでは次のトリプルを使います。

```
cpu0el-none-none-elf
```

アーキテクチャ名が `cpu0el` なのは、オリジナルの Cpu0 が `cpu0`（ビッグエンディアン）と `cpu0el`（リトルエンディアン）の 2 つを持っていて、このプロジェクトはそのうちリトルエンディアン版だけを実装しているからです。MIPS の `mips`／`mipsel` と同じ命名です。

OS が `none` なのは、OS の無いベアメタル環境だからです（Embedded Swift がこの形のトリプルを前提にしています）。

### `Triple.h`: 列挙値を足す

```cpp
enum ArchType {
    ...
    xtensa,         // Tensilica: Xtensa
    cpu0el,         // Cpu0 (little endian): cpu0el
    ...
```

### `Triple.cpp`: 名前との対応と性質を足す

`Triple.cpp` には「アーキテクチャごとの `switch` 文」がたくさんあります。新しい列挙値を足すと、`default:` の無い `switch` でコンパイラが警告を出すので、それを頼りに埋めていきます。`xtensa` など最近追加されたアーキテクチャを検索して、同じ場所に足すのが確実です。

| 関数 | 足す内容 |
|---|---|
| `getArchTypeName()` | `cpu0el` → `"cpu0el"` |
| `getArchTypePrefix()` | `"cpu0"`（組み込み関数の名前空間に使われる） |
| `getArchTypeForLLVMName()` | 文字列 → 列挙値 |
| `parseArch()` | トリプル文字列の先頭部分 → 列挙値 |
| `getDefaultFormat()` | ELF |
| `getArchPointerBitWidth()` | 32 |
| `get32BitArchVariant()` | 既に 32 ビットなので変更なし |
| `get64BitArchVariant()` | 64 ビット版は無いので `UnknownArch` |
| `getBigEndianArchVariant()` | ビッグエンディアン版は無いので `UnknownArch` |
| `isLittleEndian()` | `true` |

## 2. ELF

オブジェクトファイルや実行ファイルは ELF 形式です。ELF のヘッダには「どの CPU 用か」を表す番号（`e_machine`）があり、再配置の種類も CPU ごとに定義されます。

### `ELF.h`: 機種番号

```cpp
  EM_LOONGARCH = 258,     // LoongArch
  EM_CPU0 = 999,          // Cpu0 (unofficial value used by the Cpu0 tutorial)
```

999 は正式に割り当てられた番号ではなく、オリジナルのチュートリアルが使っている値です。

### `ELFRelocs/Cpu0.def`: 再配置の種類（新規）

```cpp
ELF_RELOC(R_CPU0_NONE,         0)
ELF_RELOC(R_CPU0_32,           2)
ELF_RELOC(R_CPU0_HI16,         5)
ELF_RELOC(R_CPU0_LO16,         6)
ELF_RELOC(R_CPU0_PC16,        10)
ELF_RELOC(R_CPU0_PC24,        13)
ELF_RELOC(R_CPU0_PC32,       248)
```

この `.def` ファイルは「X マクロ」と呼ばれる書き方で、`ELF_RELOC` マクロの定義を変えて何度も `#include` されます。あるところでは列挙値の定義に、別のところでは「番号 → 名前」の `switch` 文になります。そのため、次の各所に `#include` を 1 つずつ足します。

| ファイル | `ELF_RELOC` の展開先 |
|---|---|
| `llvm/include/llvm/BinaryFormat/ELF.h` | `enum { R_CPU0_NONE = 0, ... }` |
| `llvm/lib/Object/ELF.cpp` | `getELFRelocationTypeName()`（`llvm-readelf -r` の表示） |
| `llvm/lib/ObjectYAML/ELFYAML.cpp` | YAML との相互変換 |
| `llvm/include/module.modulemap` | ヘッダのモジュール定義（`textual header`） |

### そのほかの ELF 関連

| ファイル | 足す内容 |
|---|---|
| `llvm/lib/BinaryFormat/ELF.cpp` | 名前 ⇔ `EM_CPU0` の変換 |
| `llvm/include/llvm/Object/ELFObjectFile.h` | `EM_CPU0` → `Triple::cpu0el`、形式名 `elf32-littlecpu0`。`llvm-objdump` がファイルを読んでターゲットを決めるのに使う |
| `llvm/lib/Object/RelocationResolver.cpp` | DWARF（デバッグ情報）を読むツールが再配置を解決する方法 |

## 3. ビルド対象に加える

### `llvm/CMakeLists.txt`

```cmake
set(LLVM_ALL_EXPERIMENTAL_TARGETS
  ARC
  Cpu0
  ...
```

「実験的ターゲット」として登録します。実験的ターゲットは既定ではビルドされず、cmake に `-DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD=Cpu0` を渡したときだけビルドされます。

ターゲット名 `Cpu0` は**ディレクトリ名** `llvm/lib/Target/Cpu0` と一致させます。LLVM のビルドシステムはこの名前から、次の初期化関数を呼ぶコードを自動生成します。

```
LLVMInitializeCpu0TargetInfo()      ← TargetInfo/
LLVMInitializeCpu0Target()          ← Cpu0TargetMachine.cpp
LLVMInitializeCpu0TargetMC()        ← MCTargetDesc/
LLVMInitializeCpu0AsmPrinter()      ← Cpu0AsmPrinter.cpp
LLVMInitializeCpu0AsmParser()       ← AsmParser/
LLVMInitializeCpu0Disassembler()    ← Disassembler/
```

`AsmParser` と `Disassembler` は、それぞれのサブディレクトリが存在するときだけ呼ばれます。関数名を間違えるとリンクエラーになります。

## 4. バックエンドの入口: TargetInfo

ここからが新規ファイルです。`llvm/lib/Target/Cpu0/TargetInfo/Cpu0TargetInfo.cpp` は、バックエンドの中で最も小さな部品です。

```cpp
Target &llvm::getTheCpu0Target() {
  static Target TheCpu0Target;
  return TheCpu0Target;
}

extern "C" void LLVMInitializeCpu0TargetInfo() {
  RegisterTarget<Triple::cpu0el> X(getTheCpu0Target(), "cpu0el",
                                   "Cpu0 (32-bit little endian)", "Cpu0");
}
```

`Target` オブジェクトは、いわば「空の名札」です。バックエンドの他の部品（MC 層、TargetMachine、AsmPrinter…）は、それぞれの初期化関数の中でこの名札に自分のファクトリ関数を登録していきます。

```
                      ┌────────────────────────────┐
  llc -mtriple=cpu0el │ TargetRegistry             │
  ─────────────────►  │   "cpu0el" → TheCpu0Target ┼─► createTargetMachine  (Cpu0TargetMachine.cpp)
                      └────────────────────────────┘   createMCAsmInfo      (MCTargetDesc/)
                                                       createMCCodeEmitter  (MCTargetDesc/)
                                                       createAsmPrinter     (Cpu0AsmPrinter.cpp)
                                                       ...
```

## 確認

```console
$ build/llvm/bin/llc --version | grep cpu0
    cpu0el     - Cpu0 (32-bit little endian)

$ build/llvm/bin/llvm-readelf -h build/hello.elf | grep -E 'Data|Machine'
  Data:                              2's complement, little endian
  Machine:                           3e7
```

`llvm-readelf` の `Machine` が `3e7`（= 999）と数値で表示されるのは、`llvm-readelf` 側の「番号 → 説明文」の表に Cpu0 を足していないためです（`llvm/tools/llvm-readobj/ELFDumper.cpp` の `ElfMachineType`）。動作には影響しないので省略しています。

## 手で書くときのヒント

- まず `Triple.h` に列挙値を足してビルドし、`switch` の警告を 1 つずつ潰すと、`Triple.cpp` の変更箇所を機械的に見つけられます。
- この段階では、TargetInfo 以外のバックエンドの部品が無いとリンクが通りません（上記の初期化関数が未定義になる）。動く最小のバックエンドに必要なファイルは [12. 手で書き直すためのガイド](12-handwriting-guide.md) にまとめています。
- `Triple.h` を変更すると LLVM のほぼ全体が再コンパイルされます。最初に済ませておくと後が楽です。
