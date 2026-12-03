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

**確認**: `Triple.cpp` を含むライブラリだけを先にビルドして、`switch` の警告が残っていないかを見ます。

```console
$ scripts/build-llvm.sh LLVMTargetParser
```

トリプルの文字列が正しく解釈されるかは、clang までビルドした後なら `-print-target-triple` で分かります。先頭がアーキテクチャとして認識されると、省略したベンダが `unknown` で補われ、`none` が OS の位置に来ます。認識されない名前（ここでは `cpu0`）では、そうなりません。

```console
$ build/llvm/bin/clang --target=cpu0el-none-elf -print-target-triple
cpu0el-unknown-none-elf
$ build/llvm/bin/clang --target=cpu0-none-elf -print-target-triple
cpu0-none-unknown-elf
```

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

**確認**: ELF 関連の変更は、バックエンド本体が無くても確かめられます。`yaml2obj`・`obj2yaml`・`llvm-readobj`（`llvm-readelf`）はターゲットのライブラリをリンクしないからです。YAML から Cpu0 のオブジェクトファイルを作り、それを読み直します。

```console
$ scripts/build-llvm.sh yaml2obj obj2yaml llvm-readelf
$ cat t.yaml
--- !ELF
FileHeader:
  Class:   ELFCLASS32
  Data:    ELFDATA2LSB
  Type:    ET_REL
  Machine: EM_CPU0
Sections:
  - Name:    .text
    Type:    SHT_PROGBITS
    Content: '0000400F'
  - Name:    .rela.text
    Type:    SHT_RELA
    Info:    .text
    Relocations:
      - Offset: 0
        Symbol: msg
        Type:   R_CPU0_HI16
Symbols:
  - Name:    msg
    Binding: STB_GLOBAL
$ build/llvm/bin/yaml2obj t.yaml -o t.o
$ build/llvm/bin/llvm-readobj -h t.o | head -5

File: t.o
Format: elf32-littlecpu0
Arch: cpu0el
AddressSize: 32bit
$ build/llvm/bin/llvm-readelf -r t.o

Relocation section '.rela.text' at offset 0x38 contains 1 entries:
 Offset     Info    Type                Sym. Value  Symbol's Name + Addend
00000000  00000105 R_CPU0_HI16            00000000   msg + 0
$ build/llvm/bin/obj2yaml t.o | grep -E 'Machine|R_CPU0'
  Machine:         EM_CPU0
        Type:            R_CPU0_HI16
```

それぞれの出力が、どの変更に対応するかは次のとおりです。

| 見るところ | 対応する変更 |
|---|---|
| `yaml2obj` が `EM_CPU0` と `R_CPU0_HI16` を受け付ける | `ELFYAML.cpp` |
| `Format: elf32-littlecpu0` と `Arch: cpu0el` | `ELFObjectFile.h`（と `Triple.cpp` の名前） |
| `llvm-readelf -r` の `R_CPU0_HI16` | `ELF.cpp`（`getELFRelocationTypeName()`） |
| `obj2yaml` の `EM_CPU0` と `R_CPU0_HI16` | `ELFYAML.cpp` |

`yaml2obj` は知らない名前を数値として読もうとするので、名前が登録されていないと `invalid hex16 number`（`Machine`）や `invalid hex32 number`（再配置の `Type`）というエラーになります。`Cpu0.def` に無い番号の再配置は、`llvm-readelf -r` で `Unknown` と表示されます。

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

**確認**: cmake が生成するターゲットの一覧に `Cpu0` が入ったことを確かめます。`scripts/build-llvm.sh` は `-DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD=Cpu0` を付けて cmake を実行します。上の初期化関数を呼ぶコードは、この `.def` ファイルから作られます。

```console
$ scripts/build-llvm.sh llvm-config
$ build/llvm/bin/llvm-config --targets-built
AArch64 Cpu0
$ grep Cpu0 build/llvm/include/llvm/Config/{AsmParsers,AsmPrinters,Disassemblers,Targets}.def
build/llvm/include/llvm/Config/AsmParsers.def:LLVM_ASM_PARSER(Cpu0)
build/llvm/include/llvm/Config/AsmPrinters.def:LLVM_ASM_PRINTER(Cpu0)
build/llvm/include/llvm/Config/Disassemblers.def:LLVM_DISASSEMBLER(Cpu0)
build/llvm/include/llvm/Config/Targets.def:LLVM_TARGET(Cpu0)
```

（`AArch64` はホスト用のターゲットです。）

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

**確認**: 登録されたターゲットの一覧に、`RegisterTarget` に渡した名前と説明が出ることを確かめます。

```console
$ scripts/build-llvm.sh llc
$ build/llvm/bin/llc --version | grep cpu0
    cpu0el     - Cpu0 (32-bit little endian)
```

トリプルからターゲットが見つからないときは、次のエラーになります（ここでは、登録していない `cpu0` を指定しています）。`cpu0el` を指定してこのエラーが出るなら、`RegisterTarget<Triple::cpu0el>` の列挙値か、`Triple.cpp` の `parseArch()` を疑います。

```console
$ build/llvm/bin/llc -mtriple=cpu0-none-none-elf /dev/null
build/llvm/bin/llc: error: unable to get target for 'cpu0-none-none-elf', see --version and --triple.
```

## まとめて確認する

バックエンド全体が揃った後は、実際にリンクした実行ファイル（[02 章](02-build.md)の `build/hello.elf`）のヘッダでも確かめられます。

```console
$ build/llvm/bin/llvm-readelf -h build/hello.elf | grep -E 'Data|Machine'
  Data:                              2's complement, little endian
  Machine:                           3e7
```

`llvm-readelf` の `Machine` が `3e7`（= 999）と数値で表示されるのは、`llvm-readelf` 側の「番号 → 説明文」の表に Cpu0 を足していないためです（`llvm/tools/llvm-readobj/ELFDumper.cpp` の `ElfMachineType`）。動作には影響しないので省略しています。

## 手で書くときのヒント

- まず `Triple.h` に列挙値を足してビルドし、`switch` の警告を 1 つずつ潰すと、`Triple.cpp` の変更箇所を機械的に見つけられます。
- この段階では、TargetInfo 以外のバックエンドの部品が無いとリンクが通りません（上記の初期化関数が未定義になる）。動く最小のバックエンドに必要なファイルは [12. 手で書き直すためのガイド](12-handwriting-guide.md) にまとめています。
- `Triple.h` を変更すると LLVM のほぼ全体が再コンパイルされます。最初に済ませておくと後が楽です。
