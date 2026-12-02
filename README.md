# Cpu0 で Swift を動かす

学習用の架空の CPU「Cpu0」を LLVM に移植し、Swift（Embedded Swift）のプログラムをコンパイルして、自作のシミュレータで動かすプロジェクトです。

「自分の手で LLVM バックエンドを書き、Swift コンパイラを移植する」ための**学習用の手本と資料**として作っています。

- 対象: **Swift 6.4.2** と、対応する LLVM（swiftlang/llvm-project `swift-6.4.2-RELEASE`、LLVM 21 系）
- 実装したもの: LLVM バックエンド（約 4,500 行）、clang／lld の対応、Swift コンパイラの対応、最小限のランタイム、シミュレータ
- CPU の仕様は、オリジナルの Cpu0 チュートリアルの **Verilog 実装（`cpu0.v`）と互換**。作った実行ファイルは `cpu0.v` を変更せずにそのまま動く（cpu032II、リトルエンディアン、遅延スロットあり）

```swift
// examples/swift/hello.swift
print("Hello, Cpu0 from Swift!")
```

```console
$ scripts/cpu0-swiftc -o build/hello.elf examples/swift/hello.swift
$ sim/.build/release/cpu0sim build/hello.elf
Hello, Cpu0 from Swift!

$ scripts/cpu0-verilog -q build/hello.elf        # オリジナルの Verilog 実装で実行
Hello, Cpu0 from Swift!
```

## すぐに試す

先に、ソースの取得とビルドが必要です（合計で 1 時間ほど。詳しくは [docs/02-build.md](docs/02-build.md)）。`swift-project/`（ソース）と `build/`（ビルド生成物）は巨大なので、リポジトリには含めていません。

```console
$ scripts/fetch-sources.sh && scripts/build-llvm.sh && scripts/build-runtime.sh \
    && scripts/build-sim.sh && scripts/build-swift.sh
```

ビルドが済んだら、次のように試せます。

```console
$ scripts/run-tests.sh                  # 全テストを実行 (2〜3 分)

# Swift
$ scripts/cpu0-swiftc -o build/t.elf examples/swift/test.swift
$ sim/.build/release/cpu0sim build/t.elf

# C
$ scripts/cpu0-cc -o build/t.elf examples/c/test.c
$ sim/.build/release/cpu0sim build/t.elf

# 実行の様子を 1 命令ずつ見る
$ sim/.build/release/cpu0sim -t build/hello.elf

# 対話デバッガ (main にブレークポイント)
$ sim/.build/release/cpu0sim -b main build/hello.elf

# オリジナルの Verilog 実装で動かす (要 iverilog)
$ scripts/cpu0-verilog build/hello.elf

# 生成されたコードを見る
$ build/llvm/bin/llvm-objdump -d build/hello.elf | less
```

## 資料

資料は GitHub Pages でも読めます: <https://trickart.github.io/swift-cpu0-tutorial/>

| | |
|---|---|
| [00. 全体像](docs/00-overview.md) | 何を作ったか、どこに何があるか |
| [01. Cpu0 の仕様](docs/01-cpu0-isa.md) | レジスタ、命令、呼出規約、再配置、メモリマップ |
| [02. ビルド手順](docs/02-build.md) | 全体のビルドと動作確認 |
| [03. LLVM にターゲットを登録する](docs/03-registering-target.md) | トリプル、ELF、TargetInfo |
| [04. TableGen でターゲットを記述する](docs/04-tablegen.md) | レジスタ、命令、呼出規約の記述 |
| [05. MC 層](docs/05-mc-layer.md) | アセンブラ、逆アセンブラ、オブジェクトファイル |
| [06. コード生成](docs/06-codegen.md) | LLVM IR から命令への変換、命令選択 |
| [07. 呼出規約とスタックフレーム](docs/07-calling-convention-frame.md) | 関数呼び出し、プロローグ／エピローグ |
| [08. InstrInfo と遅延スロット](docs/08-instrinfo-branches.md) | 擬似命令の展開、分岐の解析、遅延スロット |
| [09. clang と lld の対応](docs/09-clang-lld.md) | C コンパイラとリンカ |
| [10. ランタイムとシミュレータ](docs/10-runtime-simulator.md) | 実行環境、デバッグ方法 |
| [11. Swift を Cpu0 で動かす](docs/11-swift.md) | Swift コンパイラの対応、Embedded Swift |
| [12. 手で書き直すためのガイド](docs/12-handwriting-guide.md) | 進め方、デバッグの道具、参考資料 |

ソースコードのコメントも日本語で書いてあり、資料と合わせて読めるようにしています。

## ディレクトリ

| | |
|---|---|
| `docs/` | 資料 |
| `patches/` | LLVM と Swift への変更（元のタグからの差分） |
| `scripts/` | ビルドと実行のためのスクリプト |
| `runtime/` | スタートアップコード、リンカスクリプト、最小限の C ライブラリ |
| `sim/` | Cpu0 シミュレータ（Swift Package） |
| `examples/` | C と Swift のサンプル・テスト |
| `swift-project/` | 取得したソース（パッチ適用済み。`scripts/fetch-sources.sh` で作る） |
| `build/` | ビルド生成物（`scripts/build-*.sh` で作る） |
| `ref/lbd/` | オリジナルの Cpu0 チュートリアル（`scripts/fetch-sources.sh` で取得）。`ref/lbd/lbdex/verilog/cpu0.v` が Verilog 実装 |

実装の本体は次の場所にあります。

| | |
|---|---|
| LLVM バックエンド | `swift-project/llvm-project/llvm/lib/Target/Cpu0/` |
| LLVM の回帰テスト | `swift-project/llvm-project/llvm/test/{CodeGen,MC}/Cpu0/` |
| clang | `swift-project/llvm-project/clang/lib/Basic/Targets/Cpu0.{h,cpp}`、`clang/lib/CodeGen/Targets/Cpu0.cpp` |
| lld | `swift-project/llvm-project/lld/ELF/Arch/Cpu0.cpp` |
| Swift | `swift-project/swift/lib/Basic/LangOptions.cpp` ほか（変更は 10 行ほど） |

## 動作確認の範囲

`scripts/run-tests.sh` で、次が全て成功することを確認しています。

| | cpu0sim | Verilog 実装（`cpu0.v`） |
|---|---|---|
| C（`examples/c/test.c`）: `-O0`, `-O2` | ✓ | ✓ |
| Swift（`examples/swift/test.swift`）: `-Onone`, `-O`, `-Osize` | ✓ | ✓ |
| Swift と C の相互呼び出し | ✓ | ✓ |

このほか、LLVM の回帰テスト（10 件）とシミュレータの単体テスト（14 件）があります。Verilog 実装での実行は、出力が cpu0sim と完全に一致することを確認しています。

Swift のテストは、整数・浮動小数点演算、構造体、クラス（継承・参照カウント）、列挙型、プロトコル、ジェネリクス、存在型、エラー処理、クロージャ、`Array`／`Dictionary`／`Set`／`String` を実際に実行して結果を検査します。

## 既知の制限

- Swift の並行処理（`async`／`await`）、`Int128` の除算には対応していません。
- 位置独立コード、TLS、C++ の例外、末尾呼び出し最適化には対応していません。
- オリジナルの Cpu0 のうち、リトルエンディアン（`cpu0el`）・cpu032II 命令セットだけを扱います。
- 遅延スロットは常に `nop` で埋めます（有用な命令を移す最適化はしていません）。

CPU の仕様は Verilog 実装と互換ですが、引数の渡し方などのソフトウェア側の約束（ABI）は、オリジナルのチュートリアルのコンパイラとは一部異なります。違いは [docs/01-cpu0-isa.md](docs/01-cpu0-isa.md#lbd-との違い) にまとめています。

## ライセンス

| 対象 | ライセンス |
|---|---|
| `patches/llvm-project.patch`（LLVM／clang／lld への変更） | LLVM 本体と同じ [Apache License v2.0 with LLVM Exceptions](patches/LICENSE-llvm-project.txt) |
| `patches/swift.patch`（Swift への変更） | Swift 本体と同じ [Apache License v2.0 with Runtime Library Exception](patches/LICENSE-swift.txt) |
| 上記以外（`docs/` の資料、`sim/`、`runtime/`、`scripts/`、`examples/` など） | [MIT License](LICENSE) |

`scripts/fetch-sources.sh` で取得する LLVM、Swift、オリジナルの Cpu0 チュートリアル（lbd）は、このリポジトリには含まれていません。それぞれのライセンスに従います。
