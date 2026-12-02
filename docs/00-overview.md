# 00. 全体像

このプロジェクトは、学習用の架空の CPU「Cpu0」を題材に、**Swift のソースコードが CPU の上で動くまでに必要なもの一式**を実装したものです。

- LLVM の Cpu0 バックエンド（コード生成、アセンブラ、逆アセンブラ）
- clang と lld の Cpu0 対応
- Swift コンパイラの Cpu0 対応（Embedded Swift）
- 最小限のランタイム（スタートアップコード、C ライブラリ）
- Cpu0 シミュレータ

CPU としての仕様はオリジナルの Verilog 実装（`cpu0.v`）と互換で、作った実行ファイルは `cpu0.v` を変更せずにそのまま動かせます。

対象バージョンは **Swift 6.4.2** と、それに対応する LLVM（swiftlang/llvm-project の `swift-6.4.2-RELEASE` タグ。LLVM 21 系）です。

## 何が動くか

```swift
// examples/swift/hello.swift
print("Hello, Cpu0 from Swift!")
```

```console
$ scripts/cpu0-swiftc -o build/hello.elf examples/swift/hello.swift
$ sim/.build/release/cpu0sim build/hello.elf
Hello, Cpu0 from Swift!
```

クラス、ジェネリクス、プロトコル、クロージャ、エラー処理、`Array`／`Dictionary`／`String` なども動きます（`examples/swift/test.swift`）。

## Swift のソースが動くまで

```
  hello.swift
      │
      │  swiftc (build/swift/bin/swiftc)
      │    ├─ Swift フロントエンド: 構文解析 → 型検査 → SIL → LLVM IR      [11 章]
      │    │     └─ 内蔵の clang に ABI を問い合わせる                      [09 章]
      │    └─ LLVM の Cpu0 バックエンド: LLVM IR → 機械語                   [03〜08 章]
      ▼
  hello.o   (ELF オブジェクトファイル。アドレス未確定の箇所は「再配置」として記録)
      │
      │  ld.lld (build/llvm/bin/ld.lld)                                     [09 章]
      │    + crt0.o (スタートアップ)                                        [10 章]
      │    + libc.a (putchar, malloc, memcpy, ...)                          [10 章]
      │    + libbuiltins.a (64 ビット演算、浮動小数点演算)                  [10 章]
      │    + libswiftUnicodeDataTables.a (文字列処理用の表)                 [11 章]
      ▼
  hello.elf (ELF 実行ファイル)
      │
      │  cpu0sim (sim/.build/release/cpu0sim)                               [10 章]
      │  または、オリジナルの Verilog 実装 (scripts/cpu0-verilog)
      ▼
  Hello, Cpu0 from Swift!
```

## LLVM バックエンドの構成

バックエンドは `swift-project/llvm-project/llvm/lib/Target/Cpu0/` にあります。全部で約 4,500 行です。

```
Cpu0/
├── CMakeLists.txt
│
│   ── TableGen による記述 ─────────────────────────────────────────  [04 章]
├── Cpu0.td                     ルート
├── Cpu0RegisterInfo.td         レジスタ
├── Cpu0CallingConv.td          呼出規約
├── Cpu0InstrFormats.td         命令形式 (A / L / J 型)
├── Cpu0InstrInfo.td            命令と命令選択パターン
│
│   ── コード生成 ──────────────────────────────────────────────────
├── Cpu0TargetMachine.{h,cpp}   バックエンドの入口、パスの構成      [06 章]
├── Cpu0Subtarget.{h,cpp}       各部品の持ち主                      [06 章]
├── Cpu0ISelLowering.{h,cpp}    演算の合法性の申告、呼出規約        [06, 07 章]
├── Cpu0ISelDAGToDAG.cpp        命令選択                            [06 章]
├── Cpu0SelectionDAGInfo.{h,cpp} Cpu0 固有の DAG ノード
├── Cpu0InstrInfo.{h,cpp}       コピー、スピル、擬似命令、分岐      [08 章]
├── Cpu0RegisterInfo.{h,cpp}    予約レジスタ、フレームインデックス  [07 章]
├── Cpu0FrameLowering.{h,cpp}   プロローグ／エピローグ              [07 章]
├── Cpu0DelaySlotFiller.cpp     遅延スロットを nop で埋めるパス     [08 章]
├── Cpu0MachineFunctionInfo.h   関数ごとの付加情報
├── Cpu0AsmPrinter.cpp          MachineInstr → MC 層                [06 章]
├── Cpu0MCInstLower.{h,cpp}     MachineInstr → MCInst               [06 章]
│
│   ── MC 層 (アセンブリと機械語) ──────────────────────────────────  [05 章]
├── MCTargetDesc/
│   ├── Cpu0MCTargetDesc.{h,cpp}   部品の登録
│   ├── Cpu0MCAsmInfo.{h,cpp}      アセンブリの方言
│   ├── Cpu0InstPrinter.{h,cpp}    MCInst → 文字列
│   ├── Cpu0MCCodeEmitter.cpp      MCInst → 機械語
│   ├── Cpu0AsmBackend.cpp         Fixup の適用
│   ├── Cpu0ELFObjectWriter.cpp    Fixup → 再配置
│   ├── Cpu0FixupKinds.h
│   └── Cpu0BaseInfo.h
├── AsmParser/Cpu0AsmParser.cpp       文字列 → MCInst
├── Disassembler/Cpu0Disassembler.cpp 機械語 → MCInst
└── TargetInfo/Cpu0TargetInfo.{h,cpp} ターゲットの登録              [03 章]
```

バックエンド以外で変更・追加したファイルは次のとおりです。

| 場所 | 内容 | 章 |
|---|---|---|
| `llvm/include/llvm/TargetParser/Triple.h` ほか | トリプル `cpu0el` | 03 |
| `llvm/include/llvm/BinaryFormat/ELF.h`、`ELFRelocs/Cpu0.def` ほか | ELF の機種番号と再配置 | 03 |
| `llvm/test/CodeGen/Cpu0/`、`llvm/test/MC/Cpu0/` | 回帰テスト | 05, 06 |
| `clang/lib/Basic/Targets/Cpu0.{h,cpp}` | C 言語から見たターゲットの性質 | 09 |
| `clang/lib/CodeGen/Targets/Cpu0.cpp` | C と Swift の ABI | 09 |
| `lld/ELF/Arch/Cpu0.cpp` | 再配置の解決 | 09 |
| `swift/lib/Basic/LangOptions.cpp` | `#if arch(cpu0)` | 11 |
| `swift/cmake/modules/SwiftSetIfArchBitness.cmake` | ビルドシステム | 11 |

全ての差分は `patches/llvm-project.patch` と `patches/swift.patch` にまとまっています。

## ディレクトリ構成

```
swift-cpu0-tutorial/
├── README.md
├── docs/               この資料
├── patches/            LLVM と Swift への変更 (元のタグからの差分)
├── scripts/            ビルドと実行のためのスクリプト
├── runtime/            crt0.S、リンカスクリプト、最小限の libc
├── sim/                シミュレータ (Swift Package)
├── examples/
│   ├── c/              C のサンプルとテスト
│   └── swift/          Swift のサンプルとテスト
│
├── swift-project/      取得したソース (パッチ適用済み)
│   ├── llvm-project/
│   ├── swift/
│   ├── swift-syntax/
│   ├── swift-experimental-string-processing/
│   └── cmark/
├── build/              ビルド生成物
│   ├── llvm/           clang, llc, ld.lld, llvm-objdump, ...
│   ├── swift/          swiftc, Embedded Swift 標準ライブラリ
│   ├── cmark/
│   ├── runtime/        crt0.o, libc.a, libbuiltins.a
│   └── verilog/        iverilog でコンパイルした cpu0.v
└── ref/lbd/            オリジナルの Cpu0 チュートリアル (Verilog 実装を含む)
```

## 資料の読み方

| 章 | 内容 |
|---|---|
| [01. Cpu0 の仕様](01-cpu0-isa.md) | レジスタ、命令、呼出規約、再配置、メモリマップ |
| [02. ビルド手順](02-build.md) | 全体のビルドと動作確認 |
| [03. LLVM にターゲットを登録する](03-registering-target.md) | トリプル、ELF、TargetInfo |
| [04. TableGen でターゲットを記述する](04-tablegen.md) | レジスタ、命令、呼出規約の記述 |
| [05. MC 層](05-mc-layer.md) | アセンブラ、逆アセンブラ、オブジェクトファイル |
| [06. コード生成](06-codegen.md) | LLVM IR から命令への変換の全体像、命令選択 |
| [07. 呼出規約とスタックフレーム](07-calling-convention-frame.md) | 関数呼び出し、プロローグ／エピローグ |
| [08. InstrInfo と遅延スロット](08-instrinfo-branches.md) | 擬似命令の展開、分岐の解析、遅延スロット |
| [09. clang と lld の対応](09-clang-lld.md) | C コンパイラとリンカ |
| [10. ランタイムとシミュレータ](10-runtime-simulator.md) | 実行環境、デバッグ方法 |
| [11. Swift を Cpu0 で動かす](11-swift.md) | Swift コンパイラの対応、Embedded Swift |
| [12. 手で書き直すためのガイド](12-handwriting-guide.md) | 進め方、デバッグの道具、参考資料 |

まず 01 と 02 で全体を動かしてみて、その後 03 から順に、実際のソースと見比べながら読むことを想定しています。自分で書き直すときは 12 章の順序が参考になります。

## オリジナルの Cpu0 チュートリアルとの関係

Cpu0 は、陳鍾樞氏の [Tutorial: Creating an LLVM Backend for the Cpu0 Architecture](https://jonathan2251.github.io/lbd/)（以下 lbd）で使われている CPU です。このプロジェクトは命令セットを lbd から借りていますが、実装は LLVM 21 の現在の API に合わせて新しく書いています。主な違いは次のとおりです。

| | lbd | このプロジェクト |
|---|---|---|
| 目的 | LLVM バックエンドの機能を網羅的に解説 | Swift を動かすのに必要な最小構成 |
| 対象 | C／C++（clang） | Swift（Embedded Swift）と C |
| コード量 | 多い（章ごとの段階的な構成、PIC、TLS、最適化パスなど） | 約 4,500 行 |
| シミュレータ | Verilog | Swift（lbd の Verilog 実装でもそのまま動く） |
| エンディアン | ビッグ（`cpu0`）とリトル（`cpu0el`） | リトル（`cpu0el`）のみ |
| DAG ノードの定義 | C++ の `enum` を手書き | TableGen から生成（`-gen-sd-node-info`） |
| `%hi`／`%lo` の表現 | 独自の `Cpu0MCExpr` クラス | LLVM 共通の `MCSpecifierExpr` |
| 除算 | 専用の DAG ノードと glue | 擬似命令 + レジスタ割り付け後の展開 |

lbd はより多くの話題（位置独立コード、最適化パスの自作、LLD の詳細など）を扱っているので、このプロジェクトの次に読む資料として適しています。仕様面の違いは [01 章](01-cpu0-isa.md#lbd-との違い)にまとめています。
