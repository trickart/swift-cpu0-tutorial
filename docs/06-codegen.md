# 06. コード生成: LLVM IR から Cpu0 の命令へ

この章では、バックエンドの中心である「LLVM IR を Cpu0 の命令に変換する」部分を扱います。

## コード生成パイプラインの全体像

`llc` に LLVM IR を渡すと、次の段階を順に通ります。**太字**がバックエンドの出番です。

```
LLVM IR
  │  (1) IR レベルの準備パス         … **Cpu0PassConfig::addIRPasses()**
  ▼
SelectionDAG の構築                  … **Cpu0TargetLowering::LowerFormalArguments / LowerCall / LowerReturn**
  │  (2) 型の合法化 (i64 → i32×2 など)
  │  (3) 演算の合法化                … **Cpu0TargetLowering のコンストラクタ / LowerOperation()**
  │  (4) 命令選択                    … **Cpu0InstrInfo.td のパターン / Cpu0DAGToDAGISel**
  ▼
MachineInstr (仮想レジスタ、SSA 形式)
  │  (5) 最適化
  │  (6) レジスタ割り付け            … **Cpu0RegisterInfo / Cpu0InstrInfo (コピー、スピル)**
  │  (7) プロローグ／エピローグ挿入   … **Cpu0FrameLowering / Cpu0RegisterInfo::eliminateFrameIndex()**
  │  (8) 擬似命令の展開              … **Cpu0InstrInfo::expandPostRAPseudo()**
  │  (9) 分岐の調整                  … **Cpu0InstrInfo::analyzeBranch() など**
  │  (10) 遅延スロットを埋める       … **Cpu0DelaySlotFiller**
  ▼
MachineInstr (物理レジスタ)
  │  (11) 出力                       … **Cpu0AsmPrinter / Cpu0MCInstLower** → MC 層
  ▼
アセンブリ (.s) またはオブジェクト (.o)
```

各段階の後の状態は、`llc` のオプションで見ることができます。バックエンドのデバッグではこれが最も重要な道具です。

| オプション | 表示されるもの |
|---|---|
| `-debug-only=isel` | SelectionDAG の各段階（構築直後、合法化後、命令選択後） |
| `-print-after-all` | 各パスの後の MachineInstr |
| `-print-after=finalize-isel` | 命令選択直後の MachineInstr |
| `-print-after=prologepilog` | プロローグ／エピローグ挿入後 |
| `-verify-machineinstrs` | 各パスの後で MachineInstr の整合性を検査 |
| `-view-isel-dags` など | DAG を Graphviz で表示（`dot` が必要） |

`-debug-only` はアサーション有効のビルド（`LLVM_ENABLE_ASSERTIONS=ON`）でだけ使えます。

## 例で追う

次の関数が Cpu0 の命令になるまでを追ってみます。

```llvm
@g = global i32 5

define i32 @f(i32 %a, i32 %b) {
  %x = load i32, ptr @g
  %c = icmp slt i32 %a, %b
  %s = select i1 %c, i32 %x, i32 100000
  ret i32 %s
}
```

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -debug-only=isel f.ll -o /dev/null
```

### 構築直後の DAG

```
Initial selection DAG: %bb.0 'f:'
  t0: ch,glue = EntryToken
        t2: i32,ch = CopyFromReg t0, Register:i32 %0
        t4: i32,ch = CopyFromReg t0, Register:i32 %1
      t10: i1 = setcc t2, t4, setlt:ch
      t8: i32,ch = load<(dereferenceable load (s32) from @g)> t0, GlobalAddress:i32<ptr @g> 0, undef:i32
    t12: i32 = select t10, t8, Constant:i32<100000>
  t14: ch,glue = CopyToReg t0, Register:i32 $v0, t12
  t15: ch = Cpu0ISD::RET_GLUE t14, Register:i32 $v0, t14:1
```

SelectionDAG は、基本ブロック 1 つ分の計算を有向グラフで表したものです。読み方:

- `t12: i32 = select t10, t8, Constant:i32<100000>` … ノード `t12` は `select` 演算で、入力は `t10`, `t8`, 定数。結果の型は `i32`
- `ch`（chain）… 副作用の順序を表す辺。`load` や `store`、呼び出しはチェインでつながる
- `glue` … 「必ず隣り合って出力されなければならない」ノード同士をつなぐ辺
- `CopyFromReg %0` … 引数 `%a`。`LowerFormalArguments()` が作った
- `Cpu0ISD::RET_GLUE` … `LowerReturn()` が作った Cpu0 固有のノード

この時点では、まだほぼターゲット非依存です。比較結果の型が `i1` であることに注目してください。

### 合法化後の DAG

```
Optimized legalized selection DAG: %bb.0 'f:'
        t2: i32,ch = CopyFromReg t0, Register:i32 %0
        t4: i32,ch = CopyFromReg t0, Register:i32 %1
      t16: i32 = setcc t2, t4, setlt:ch
          t21: i32 = Cpu0ISD::HI TargetGlobalAddress:i32<ptr @g> 0 [TF=1]
          t23: i32 = Cpu0ISD::LO TargetGlobalAddress:i32<ptr @g> 0 [TF=2]
        t24: i32 = or t21, t23
      t8: i32,ch = load<(dereferenceable load (s32) from @g)> t0, t24, undef:i32
    t12: i32 = select t16, t8, Constant:i32<100000>
  t14: ch,glue = CopyToReg t0, Register:i32 $v0, t12
  t15: ch = Cpu0ISD::RET_GLUE t14, Register:i32 $v0, t14:1
```

「合法化（legalize）」は、ターゲットが扱えない型や演算を、扱えるものに置き換える処理です。2 か所変わっています。

1. **型の合法化**: `setcc` の結果が `i1` から `i32` になりました。Cpu0 のレジスタクラスが持てる型は `i32` だけだと申告しているためです。
2. **演算の合法化**: `GlobalAddress` が `(or (Cpu0ISD::HI @g), (Cpu0ISD::LO @g))` になりました。`GlobalAddress` を `Custom` と申告しており、`Cpu0TargetLowering::LowerGlobalAddress()` が呼ばれた結果です。`[TF=1]` は `%hi`、`[TF=2]` は `%lo` を表すフラグです。

### 命令選択後の DAG

```
Selected selection DAG: %bb.0 'f:'
          t21: i32 = LUi TargetGlobalAddress:i32<ptr @g> 0 [TF=1]
        t24: i32 = ORi t21, TargetGlobalAddress:i32<ptr @g> 0 [TF=2]
      t8: i32,ch = LD<Mem:(dereferenceable load (s32) from @g)> t24, TargetConstant:i32<0>, t0
        t2: i32,ch = CopyFromReg t0, Register:i32 %0
        t4: i32,ch = CopyFromReg t0, Register:i32 %1
      t16: i32 = SLT t2, t4
        t28: i32 = LUi TargetConstant:i32<1>
      t11: i32 = ORi t28, TargetConstant:i32<34464>
    t12: i32 = MOVN t8, t16, t11
  t14: ch,glue = CopyToReg t0, Register:i32 $v0, t12
  t15: ch = RetLR Register:i32 $v0, t14, t14:1
```

全てのノードが Cpu0 の命令になりました。それぞれ、td のどのパターンが使われたかを確認してみてください。

| 変換 | 使われたパターン |
|---|---|
| `Cpu0ISD::HI @g` → `LUi` | `AddrPat` の `(Cpu0Hi Sym:$in)` |
| `or t21, (Cpu0ISD::LO @g)` → `ORi` | `AddrPat` の `(or CPURegs:$hi, (Cpu0Lo Sym:$lo))` |
| `load` → `LD t24, 0` | `LD` の定義 + `SelectAddr()` |
| `setcc ... setlt` → `SLT` | `SLT` の定義 |
| `Constant<100000>` → `LUi 1` + `ORi 34464` | `(i32 imm:$imm)` のパターン（100000 = 1×65536 + 34464） |
| `select` → `MOVN` | `(select CPURegs:$cond, ...)` のパターン |
| `Cpu0ISD::RET_GLUE` → `RetLR` | `RetLR` の定義 |

### MachineInstr

DAG は一列に並べられ（スケジューリング）、`MachineInstr` の列になります。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -print-after=finalize-isel f.ll -o /dev/null
```

```
bb.0 (%ir-block.0):
  liveins: $a0, $a1
  %1:cpuregs = COPY $a1
  %0:cpuregs = COPY $a0
  %2:cpuregs = SLT %0:cpuregs, %1:cpuregs
  %3:cpuregs = LUi 1
  %4:cpuregs = ORi killed %3:cpuregs, 34464
  %5:cpuregs = LUi target-flags(cpu0-abs-hi) @g
  %6:cpuregs = ORi killed %5:cpuregs, target-flags(cpu0-abs-lo) @g
  %7:cpuregs = LD killed %6:cpuregs, 0 :: (dereferenceable load (s32) from @g)
  %8:cpuregs = MOVN killed %7:cpuregs, killed %2:cpuregs, %4:cpuregs(tied-def 0)
  $v0 = COPY %8:cpuregs
  RetLR implicit $v0
```

`%0` などは**仮想レジスタ**で、個数に制限がありません。`$a0` のように `$` が付くのは物理レジスタです。この段階では「各仮想レジスタへの代入は 1 回だけ」（SSA 形式）です。

レジスタ割り付けとプロローグ／エピローグ挿入の後はこうなります。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -print-after=prologepilog f.ll -o /dev/null
```

```
bb.0 (%ir-block.0):
  liveins: $a0, $a1
  $v1 = SLT killed $a0, killed $a1
  $v0 = LUi 1
  $v0 = ORi killed $v0, 34464
  $a0 = LUi target-flags(cpu0-abs-hi) @g
  $a0 = ORi killed $a0, target-flags(cpu0-abs-lo) @g
  $a0 = LD killed $a0, 0 :: (dereferenceable load (s32) from @g)
  $v0 = MOVN killed $a0, killed $v1, killed $v0(tied-def 0)
  RetLR implicit $v0
```

仮想レジスタが全て物理レジスタになり、不要になった `COPY` は消えました。この関数はスタックを使わないので、プロローグ／エピローグはありません。最後に `RetLR` が `ret $lr` に展開され、その遅延スロットに `nop` が入って、アセンブリになります。

```
f:
	slt	$v1, $a0, $a1
	lui	$v0, 1
	ori	$v0, $v0, 34464
	lui	$a0, %hi(g)
	ori	$a0, $a0, %lo(g)
	ld	$a0, 0($a0)
	movn	$v0, $a0, $v1
	ret	$lr
	nop
```

以下、各段階を担当するクラスを順に見ていきます。

## TargetMachine: バックエンドの入口

`Cpu0TargetMachine.cpp` は、バックエンド全体の入口です。

### データレイアウト

```cpp
static std::string computeDataLayout(const Triple &TT) {
  std::string Ret;
  Ret += "e";           // リトルエンディアン
  Ret += "-m:e";        // ELF 形式のシンボル名修飾
  Ret += "-p:32:32";    // ポインタは 32 ビット、32 ビット境界
  Ret += "-i8:8:32";    // i8  は ABI 上 8 ビット境界、推奨 32 ビット境界
  Ret += "-i16:16:32";  // i16 は ABI 上 16 ビット境界、推奨 32 ビット境界
  Ret += "-i64:64";     // i64 は 64 ビット境界
  Ret += "-n32";        // CPU が自然に扱える整数幅は 32 ビット
  Ret += "-S64";        // スタックは 64 ビット (8 バイト) 境界
  return Ret;
}
```

データレイアウト文字列は、型のサイズとアラインメントを LLVM に伝えます。**clang 側（`clang/lib/Basic/Targets/Cpu0.h`）と完全に同じ文字列でなければなりません**。食い違うと「clang が出力した IR のレイアウトが、バックエンドの想定と違う」というアサーションで止まります。

### パスの追加

```cpp
void Cpu0PassConfig::addIRPasses() {
  // Cpu0 にはアトミック命令がないので、通常の load/store に置き換える
  addPass(createLowerAtomicPass());
  TargetPassConfig::addIRPasses();
}

bool Cpu0PassConfig::addInstSelector() {
  addPass(createCpu0ISelDag(getCpu0TargetMachine(), getOptLevel()));
  return false;
}

void Cpu0PassConfig::addPreEmitPass() {
  // 届かない分岐を「条件を反転した短い分岐 + jmp」に書き換える
  addPass(&BranchRelaxationPassID);
  // 遅延スロットを持つ命令の直後に nop を入れる (必ず最後)
  addPass(createCpu0DelaySlotFillerPass());
}
```

`TargetPassConfig` は、コード生成パイプラインにターゲット固有のパスを差し込むためのクラスです。必須なのは `addInstSelector()` だけです。

命令選択パスには、必ず最適化レベル（`getOptLevel()`）を渡します。渡し忘れると既定値（最適化あり）で動いてしまい、`-O0` のときに後段のパスと食い違って落ちることがあります（実際に Swift の `-Onone` ビルドで踏みました。[11 章](11-swift.md)参照）。

`createLowerAtomicPass()` は、`atomicrmw` や `cmpxchg` といったアトミック操作を普通の `load`／`store` に置き換える LLVM の既製パスです。Cpu0 はシングルコアで割り込みも無い想定なので、これで問題ありません。Swift の参照カウントがアトミック操作を使うため、これが無いと Swift のコードはコンパイルできません。

## Subtarget: 部品の持ち主

`Cpu0Subtarget` は、コード生成の各部品を所有するクラスです。

```cpp
class Cpu0Subtarget : public Cpu0GenSubtargetInfo {
  ...
  Cpu0FrameLowering FrameLowering;   // スタックフレーム
  Cpu0InstrInfo InstrInfo;           // 命令の情報 (RegisterInfo も持つ)
  Cpu0TargetLowering TLInfo;         // SelectionDAG の設定
  Cpu0SelectionDAGInfo TSInfo;       // 固有ノードの情報
};
```

LLVM の共通コードは `MF.getSubtarget().getInstrInfo()` のように、Subtarget 経由で各部品を取得します。本来 Subtarget は「同じアーキテクチャの中の CPU ごとの違い」（拡張命令の有無など）を表すものですが、Cpu0 では違いが無いので単なる入れ物になっています。

## TargetLowering: 何ができるかを申告する

`Cpu0ISelLowering.cpp` のコンストラクタは、「Cpu0 はどの型・どの演算を直接扱えるか」を LLVM に申告します。

### レジスタクラスと型

```cpp
addRegisterClass(MVT::i32, &Cpu0::CPURegsRegClass);
computeRegisterProperties(STI.getRegisterInfo());
```

「`i32` は `CPURegs` クラスのレジスタに載る」という宣言です。これだけで、LLVM は次のことを自動的に行います。

- `i1`, `i8`, `i16` → `i32` に拡張して扱う
- `i64` → 2 つの `i32` に分割して扱う
- `float`, `double` → 載せられるレジスタが無いので、演算は全てライブラリ関数の呼び出しにする（`__adddf3` など。値自体は `i32`／`i32`×2 として運ぶ）

Cpu0 に浮動小数点命令が無くても `double` を使う C のコードがコンパイルできるのは、このためです。ライブラリ関数の実体は compiler-rt が提供します（[10 章](10-runtime-simulator.md)）。

### 演算ごとの扱い

```cpp
setOperationAction(ISD::BR_CC, MVT::i32, Expand);
setOperationAction(ISD::GlobalAddress, MVT::i32, Custom);
```

各演算について、次の 4 つのどれかを指定します。

| 指定 | 意味 |
|---|---|
| `Legal`（既定値） | そのまま命令にできる（td にパターンがある） |
| `Expand` | LLVM が、他の演算の組み合わせかライブラリ呼び出しに置き換える |
| `Custom` | `LowerOperation()` で自分で変換する |
| `Promote` | より大きい型で計算する |

**既定値が `Legal`** である点に注意してください。パターンを書いていない演算を `Legal` のままにしておくと、命令選択の段階で次のエラーになります。

```
LLVM ERROR: Cannot select: t5: i32 = cttz t2
```

このエラーが出たら、(a) td にパターンを足す、(b) `Expand` にする、(c) `Custom` にして自分で変換する、のいずれかで対処します。Cpu0 での主な指定は次のとおりです。

| 演算 | 指定 | 結果 |
|---|---|---|
| `BR_CC`, `SELECT_CC` | Expand | 「比較」+「分岐／選択」に分解される |
| `BR_JT`（switch のジャンプテーブル） | Expand | テーブルから読んで `jr` |
| `SMUL_LOHI`, `SDIVREM` など | Expand | `MULHS` + `MUL` などに分解される |
| `SHL_PARTS` など（64 ビットシフト） | Expand | `__ashldi3` などの呼び出し |
| `CTTZ`, `CTPOP`, `BSWAP` | Expand | シフトと論理演算の組み合わせ |
| `SIGN_EXTEND_INREG` | Expand | 左シフト + 算術右シフト |
| `DYNAMIC_STACKALLOC` | Expand | `sp` を直接操作 |
| `GlobalAddress` など | Custom | `lui` + `ori` |
| `VASTART` | Custom | 可変長引数の先頭アドレスを保存 |

`Expand` で済ませられるものが多いことが分かると思います。最初は最低限の命令のパターンだけを書き、足りないものを `Expand` にしていけば、少ない記述で広い範囲の IR をコンパイルできます。

### カスタム変換の例: シンボルのアドレス

```cpp
template <class NodeTy>
SDValue Cpu0TargetLowering::getAddr(NodeTy *N, SelectionDAG &DAG) const {
  SDLoc DL(N);
  EVT Ty = getPointerTy(DAG.getDataLayout());
  SDValue Hi = DAG.getNode(Cpu0ISD::HI, DL, Ty,
                           getTargetNode(N, Ty, DAG, Cpu0II::MO_ABS_HI));
  SDValue Lo = DAG.getNode(Cpu0ISD::LO, DL, Ty,
                           getTargetNode(N, Ty, DAG, Cpu0II::MO_ABS_LO));
  return DAG.getNode(ISD::OR, DL, Ty, Hi, Lo);
}
```

`GlobalAddress`（グローバル変数や関数のアドレス）は、32 ビットの値なので 1 命令では作れません。そこで上位 16 ビットと下位 16 ビットに分け、`or` でつなぎます。

`getTargetNode()` は `TargetGlobalAddress` ノードを作ります。名前に `Target` が付くノードは「これ以上変換しないでほしい」という印で、合法化の対象になりません。第 4 引数のフラグ（`MO_ABS_HI`／`MO_ABS_LO`）は、最終的に `Cpu0MCInstLower` が `%hi()`／`%lo()` に変換します。

フラグが MC 層の Fixup になるまでの流れをまとめると、次のようになります。

```
Cpu0ISelLowering   TargetGlobalAddress @g [flag = MO_ABS_HI]
        ↓ 命令選択
MachineInstr       LUi target-flags(cpu0-abs-hi) @g
        ↓ Cpu0MCInstLower
MCInst             LUi  %hi(g)                    (MCSpecifierExpr, S_ABS_HI)
        ↓ Cpu0MCCodeEmitter
機械語 + Fixup     0f 40 00 00 + fixup_Cpu0_HI16
        ↓ Cpu0ELFObjectWriter
再配置             R_CPU0_HI16 g
```

## 命令選択: `Cpu0ISelDAGToDAG.cpp`

命令選択のほとんどは、td のパターンから生成された `SelectCode()` が行います。手書きが必要なのは次の 2 つです。

### アドレッシングモード: `SelectAddr()`

```cpp
bool Cpu0DAGToDAGISel::SelectAddr(SDValue Addr, SDValue &Base,
                                  SDValue &Offset) {
  // スタック上のオブジェクト: フレームインデックスをそのままベースにする
  if (auto *FIN = dyn_cast<FrameIndexSDNode>(Addr)) {
    Base = CurDAG->getTargetFrameIndex(FIN->getIndex(), VT);
    Offset = CurDAG->getTargetConstant(0, DL, VT);
    return true;
  }

  // (add base, 定数) で定数が 16 ビットに収まるなら、オフセットに畳み込む
  if (CurDAG->isBaseWithConstantOffset(Addr)) {
    auto *CN = cast<ConstantSDNode>(Addr.getOperand(1));
    if (isInt<16>(CN->getSExtValue())) {
      ...
      Offset = CurDAG->getSignedTargetConstant(CN->getSExtValue(), DL, VT);
      return true;
    }
  }

  // それ以外: アドレス全体を計算してレジスタに入れ、オフセットは 0
  Base = Addr;
  Offset = CurDAG->getTargetConstant(0, DL, VT);
  return true;
}
```

td の `def addr : ComplexPattern<iPTR, 2, "SelectAddr", ...>` から呼ばれます。ロード／ストアのアドレスを「ベース + オフセット」に分解する関数で、`p[3]` のようなアクセスを `ld $v0, 12($a0)` の 1 命令にできるのは、ここで加算をオフセットに畳み込んでいるからです。

**フレームインデックス**は、スタック上のオブジェクト（ローカル変数など）を表す抽象的な番号です。この時点ではスタックフレームの大きさが決まっていないので、実際のオフセットは分かりません。後で `eliminateFrameIndex()` が `sp + オフセット` に置き換えます（[07 章](07-calling-convention-frame.md)）。

### 特別扱いするノード: `Select()`

```cpp
void Cpu0DAGToDAGISel::Select(SDNode *N) {
  ...
  switch (N->getOpcode()) {
  case ISD::Constant:
    // 定数 0 は zero レジスタをそのまま使う (命令を生成しない)
    if (VT == MVT::i32 && cast<ConstantSDNode>(N)->isZero()) {
      SDValue New = CurDAG->getCopyFromReg(CurDAG->getEntryNode(), DL,
                                           Cpu0::ZERO, MVT::i32);
      ReplaceNode(N, New.getNode());
      return;
    }
    break;

  case ISD::FrameIndex: {
    // スタック上のオブジェクトのアドレスそのもの: addiu $dst, <fi>, 0
    ...
  }
  }

  // 残りは td のパターンに任せる
  SelectCode(N);
}
```

## 出力: `Cpu0AsmPrinter.cpp` と `Cpu0MCInstLower.cpp`

最終段階では、`MachineInstr` を `MCInst` に変換して MC 層に渡します。

```cpp
void Cpu0AsmPrinter::emitInstruction(const MachineInstr *MI) {
  Cpu0MCInstLower MCInstLowering(OutContext, *this);

  // 遅延スロットを持つ命令は、直後の nop と束 (bundle) になっている。
  // この関数は束の先頭でしか呼ばれないので、束の中身を順に出力する。
  MachineBasicBlock::const_instr_iterator I = MI->getIterator();
  MachineBasicBlock::const_instr_iterator E = MI->getParent()->instr_end();
  do {
    MCInst TmpInst;
    MCInstLowering.Lower(&*I, TmpInst);
    EmitToStreamer(*OutStreamer, TmpInst);
  } while (++I != E && I->isInsideBundle());
}
```

束（bundle）については [08 章](08-instrinfo-branches.md)の遅延スロットの節で説明します。遅延スロットが無い CPU なら、ループは不要で 3 行で済みます。

`OutStreamer` がアセンブリ出力用なら `Cpu0InstPrinter` で文字列に、オブジェクト出力用なら `Cpu0MCCodeEmitter` で機械語になります。コード生成側はどちらなのかを意識しません。

`Cpu0MCInstLower::Lower()` はオペランドを 1 つずつ変換します。

| `MachineOperand` | `MCOperand` |
|---|---|
| レジスタ（明示的） | レジスタ |
| レジスタ（暗黙） | 出力しない |
| 即値 | 即値 |
| 基本ブロック | ラベルを指す式 |
| グローバル変数／外部シンボル | シンボルを指す式（フラグに応じて `%hi`／`%lo` で包む） |
| レジスタマスク | 出力しない |

関数の先頭ラベルやグローバル変数のデータ、セクションの切り替えなどは、基底クラスの `AsmPrinter` が全て出力してくれます。

## 確認

回帰テストは `llvm/test/CodeGen/Cpu0/` にあります。`FileCheck` を使って「この IR からはこの命令が出る」ことを検査します。

```console
$ build/llvm/bin/llvm-lit -v swift-project/llvm-project/llvm/test/CodeGen/Cpu0
```

テストは次のような形です（`arith.ll` より）。

```llvm
; RUN: llc -mtriple=cpu0el-none-none-elf -verify-machineinstrs < %s | FileCheck %s

define i32 @add_imm(i32 %a) {
; CHECK-LABEL: add_imm:
; CHECK:       addiu $v0, $a0, -5
  %r = add i32 %a, -5
  ret i32 %r
}
```

## 手で書くときのヒント

- 最初の目標は「`ret i32 0` だけの関数をコンパイルする」ことです。そこから `add`、ロード／ストア、分岐、関数呼び出しと、IR の機能を 1 つずつ増やしていくと、エラーの原因を絞り込みやすくなります。
- `Cannot select` が出たら、エラーメッセージの DAG ノードを見て、パターンを足すか `Expand` にします。
- 出力が期待と違うときは、`-debug-only=isel` で DAG を、`-print-after-all` で MachineInstr を見て、どの段階でおかしくなったかを特定します。
- `-verify-machineinstrs` は常に付けておくと、命令の属性（`isTerminator` など）や暗黙のレジスタ定義の間違いを早期に検出できます。
