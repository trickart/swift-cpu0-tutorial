# 02. ビルド手順

## 必要なもの

| | 動作確認した環境 |
|---|---|
| OS | macOS（Apple Silicon） |
| Xcode | Swift 6.4.2 を含むもの（Swift コンパイラ自身のビルドに使う） |
| CMake | 4.5.0 |
| Ninja | 1.13.2 |
| Python | 3.x（LLVM のテストランナー `llvm-lit` が使う） |
| Icarus Verilog | 13.0（オリジナルの Verilog 実装で動かす場合。無くても他は動く） |
| ディスク | 約 10GB（ソース 2.8GB、LLVM のビルド 4.4GB、Swift のビルド 1.1GB） |

CMake、Ninja、Icarus Verilog は Homebrew で入ります（`brew install cmake ninja icarus-verilog`）。

Intel Mac や Linux でもビルドできるはずですが、試していません。その場合は `scripts/build-llvm.sh` の `LLVM_TARGETS_TO_BUILD` と、`scripts/build-swift.sh` のホスト関係の設定を変更する必要があります。

## 手順

リポジトリのルート（この `docs/` の親ディレクトリ）で実行します。

```console
$ scripts/fetch-sources.sh     # ソースの取得とパッチの適用      (数分)
$ scripts/build-llvm.sh        # LLVM / clang / lld              (20〜30 分)
$ scripts/build-runtime.sh     # crt0.o, libc.a, libbuiltins.a   (数秒)
$ scripts/build-sim.sh         # シミュレータ                    (1 分)
$ scripts/build-swift.sh       # Swift コンパイラと標準ライブラリ (20〜30 分)
$ scripts/run-tests.sh         # 動作確認                        (2〜3 分)
```

時間は 10 コアの Apple Silicon での目安です。

`swift-project/` と `build/` が既にある場合は、各スクリプトは差分だけをビルドします。

### 1. ソースの取得: `fetch-sources.sh`

次の 5 つのリポジトリを、`swift-6.4.2-RELEASE` タグで `swift-project/` に取得します。

| リポジトリ | 内容 |
|---|---|
| `swiftlang/llvm-project` | LLVM、clang、lld、compiler-rt（Swift 用のフォーク） |
| `swiftlang/swift` | Swift コンパイラと標準ライブラリ |
| `swiftlang/swift-syntax` | Swift コンパイラが使う構文解析ライブラリ |
| `swiftlang/swift-experimental-string-processing` | Swift コンパイラが使う正規表現パーサ |
| `swiftlang/swift-cmark` | Swift コンパイラが使う Markdown パーサ |

その後、`patches/llvm-project.patch` と `patches/swift.patch` を適用します。

あわせて、オリジナルの Cpu0 チュートリアル（[Jonathan2251/lbd](https://github.com/Jonathan2251/lbd)）を `ref/lbd/` に取得します。この中の Verilog 実装（`ref/lbd/lbdex/verilog/cpu0.v`）を、変更せずにそのまま使います。

Swift の通常の開発では `utils/update-checkout` で 30 個以上のリポジトリを取得しますが、コンパイラと Embedded Swift 標準ライブラリだけなら、この 5 つで足ります。

**LLVM は必ず Swift 用のフォーク（swiftlang/llvm-project）を使います。** Swift コンパイラは、本家の LLVM には無い変更に依存しているためです。

### 2. LLVM: `build-llvm.sh`

```bash
cmake -G Ninja -S swift-project/llvm-project/llvm -B build/llvm \
  -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_ENABLE_ASSERTIONS=ON \
  -DLLVM_ENABLE_PROJECTS="clang;lld" \
  -DLLVM_TARGETS_TO_BUILD="AArch64" \
  -DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD="Cpu0" \
  ...
ninja -C build/llvm
```

| オプション | 意味 |
|---|---|
| `LLVM_ENABLE_PROJECTS="clang;lld"` | LLVM 本体に加えて clang と lld もビルドする |
| `LLVM_TARGETS_TO_BUILD="AArch64"` | ホスト用のバックエンド。Swift コンパイラのビルドに必要 |
| `LLVM_EXPERIMENTAL_TARGETS_TO_BUILD="Cpu0"` | Cpu0 バックエンドを有効にする |
| `LLVM_ENABLE_ASSERTIONS=ON` | アサーションを有効にする。**バックエンド開発では必須**。`-debug-only` もこれが無いと使えない |
| `CMAKE_BUILD_TYPE=Release` | 最適化あり。Debug ビルドは非常に遅く、ディスクも数十 GB 使う |

引数を付けると、指定したターゲットだけをビルドします。バックエンドを書き換えながら試すときに便利です。

```console
$ scripts/build-llvm.sh llc                    # コード生成だけ試したい (数十秒)
$ scripts/build-llvm.sh llc llvm-mc llvm-objdump
$ scripts/build-llvm.sh clang lld
```

### 3. ランタイム: `build-runtime.sh`

`runtime/Makefile` を実行します。ここで初めて、自分でビルドした clang が Cpu0 のコードを生成します。compiler-rt の約 80 個のファイルがコンパイルできれば、バックエンドはかなり動いていると言えます。

### 4. シミュレータ: `build-sim.sh`

```console
$ swift build -c release --package-path sim
```

普通の Swift Package です。インストール済みの Swift でビルドします。

### 5. Swift: `build-swift.sh`

cmark → Swift コンパイラ → Embedded Swift 標準ライブラリの順にビルドします。詳細は [11 章](11-swift.md#ビルド)を参照してください。

```console
$ scripts/build-swift.sh compiler    # コンパイラだけ
$ scripts/build-swift.sh stdlib      # 標準ライブラリだけ
```

リンク時に `ld: warning: object file ... was built for newer 'macOS' version` という警告が大量に出ることがありますが、LLVM と Swift でデプロイメントターゲットの指定が違う場合に出るもので、無害です。

## 動作確認

```console
$ scripts/run-tests.sh
== LLVM 回帰テスト
PASS  llvm-lit CodeGen/Cpu0 MC/Cpu0
== シミュレータの単体テスト
PASS  swift test (sim)
== C
PASS  examples/c/test.c -O0 (ビルド)
PASS  examples/c/test.c -O0 [cpu0sim]
PASS  examples/c/test.c -O0 [verilog]
...
== Swift
PASS  examples/swift/test.swift -Onone (ビルド)
PASS  examples/swift/test.swift -Onone [cpu0sim]
PASS  examples/swift/test.swift -Onone [verilog]
...
全てのテストに成功しました
```

C と Swift のテストは、同じ実行ファイルを cpu0sim とオリジナルの Verilog 実装の両方で実行し、出力が一致することを確認します。`iverilog` が無い場合、Verilog 実装での実行は省略されます。

個別に試す場合は次のようにします。

```console
# C
$ scripts/cpu0-cc -o build/hello.elf examples/c/hello.c
$ sim/.build/release/cpu0sim build/hello.elf
Hello, Cpu0!

# Swift
$ scripts/cpu0-swiftc -o build/hello_swift.elf examples/swift/hello.swift
$ sim/.build/release/cpu0sim build/hello_swift.elf
Hello, Cpu0 from Swift!

# 同じ実行ファイルを、オリジナルの Verilog 実装で動かす
$ scripts/cpu0-verilog build/hello_swift.elf
```

`cpu0-verilog` については [10 章](10-runtime-simulator.md)を参照してください。

## 変更したときの再ビルド

| 変更したもの | 再ビルド |
|---|---|
| LLVM バックエンド（C / LLVM IR で試す） | `scripts/build-llvm.sh llc clang` |
| LLVM バックエンド（Swift で試す） | `scripts/build-llvm.sh` の後に `scripts/build-swift.sh compiler`（再リンクのみ、1〜2 分） |
| lld | `scripts/build-llvm.sh lld` |
| `runtime/` | `scripts/build-runtime.sh` |
| `sim/` | `scripts/build-sim.sh` |
| Swift コンパイラ | `scripts/build-swift.sh compiler` |
| Swift 標準ライブラリ | `scripts/build-swift.sh stdlib` |

バックエンドが生成するコードを変えた場合（呼出規約を変えたなど）は、ランタイムも作り直す必要があります。`runtime/Makefile` はコンパイラの更新を検知しないので、`scripts/build-runtime.sh clean` で全て作り直してください。

`Triple.h` や `ELF.h` のような LLVM 全体から参照されるヘッダを変更すると、ほぼ全体の再コンパイルになります。

## パッチの作り直し

`swift-project/` 以下で行った変更は、次のスクリプトで `patches/` に書き出せます。

```console
$ scripts/make-patches.sh
patches/llvm-project.patch: 85 files
patches/swift.patch: 2 files
```

`swift-project/` 以下の各リポジトリは、変更をコミットしていない状態（タグのチェックアウト + 作業ツリーの変更）です。`git -C swift-project/llvm-project status` や `git diff` で変更内容を確認できます。

## スクリプト一覧

| スクリプト | 内容 |
|---|---|
| `scripts/env.sh` | 共通設定。他のスクリプトから読み込まれる |
| `scripts/fetch-sources.sh` | ソースの取得とパッチの適用 |
| `scripts/build-llvm.sh [ターゲット...]` | LLVM／clang／lld のビルド |
| `scripts/build-runtime.sh [clean]` | ランタイムのビルド |
| `scripts/build-sim.sh` | シミュレータのビルド |
| `scripts/build-swift.sh [compiler\|stdlib]` | Swift のビルド |
| `scripts/cpu0-cc` | C のソース → Cpu0 の実行ファイル |
| `scripts/cpu0-swiftc` | Swift のソース → Cpu0 の実行ファイル |
| `scripts/cpu0-verilog [-q]` | 実行ファイルをオリジナルの Verilog 実装で実行する |
| `scripts/run-tests.sh` | テストの実行 |
| `scripts/make-patches.sh` | 変更をパッチに書き出す |
