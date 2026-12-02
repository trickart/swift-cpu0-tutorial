# 08. InstrInfo と遅延スロット: 命令選択の後の処理

命令選択が終わった後も、LLVM の共通パスは命令を追加・削除・並べ替えます。レジスタ割り付けはコピーやスピルの命令を挿入し、分岐の最適化は基本ブロックを並べ替えて分岐を付け替えます。そのとき「Cpu0 でレジスタをコピーする命令は何か」「この分岐の条件を反転するには」といった質問に答えるのが `Cpu0InstrInfo` です。

| フック | 使うパス | 聞かれること |
|---|---|---|
| `copyPhysReg` | レジスタ割り付け | レジスタ間コピーの命令 |
| `storeRegToStackSlot`／`loadRegFromStackSlot` | レジスタ割り付け、PEI | スタックへの退避・復帰の命令 |
| `expandPostRAPseudo` | 擬似命令の展開 | 擬似命令を実命令にする方法 |
| `analyzeBranch`／`insertBranch`／`removeBranch`／`reverseBranchCondition` | 分岐の最適化、ブロック配置 | 分岐の解析と付け替え |
| `getInstSizeInBytes`／`isBranchOffsetInRange`／`getBranchDestBlock` | BranchRelaxation | 分岐が届くかどうか |

この章の最後では、コード生成の最終段で動く Cpu0 独自のパス `Cpu0DelaySlotFiller`（遅延スロットを `nop` で埋める）も扱います。

## コピー・退避・復帰

```cpp
// レジスタ間コピー: addu $dst, $src, $zero
void Cpu0InstrInfo::copyPhysReg(MachineBasicBlock &MBB,
                                MachineBasicBlock::iterator I,
                                const DebugLoc &DL, Register DestReg,
                                Register SrcReg, bool KillSrc,
                                bool RenamableDest, bool RenamableSrc) const {
  BuildMI(MBB, I, DL, get(Cpu0::ADDu), DestReg)
      .addReg(SrcReg, getKillRegState(KillSrc))
      .addReg(Cpu0::ZERO);
}

// レジスタをスタックスロットへ退避: st $src, <fi>
void Cpu0InstrInfo::storeRegToStackSlot(...) const {
  BuildMI(MBB, I, DL, get(Cpu0::ST))
      .addReg(SrcReg, getKillRegState(IsKill))
      .addFrameIndex(FrameIndex)
      .addImm(0)
      .setMIFlag(Flags);
}
```

命令選択直後の `MachineInstr` には、`COPY` というターゲット非依存の擬似命令が含まれています。レジスタ割り付けの後、残った `COPY` が `copyPhysReg()` で実命令に変換されます。

`storeRegToStackSlot()` は、レジスタが足りなくなったときのスピルと、保存レジスタの退避の両方に使われます。アドレスはフレームインデックスのままにしておけば、後で `eliminateFrameIndex()` が解決します。

`getKillRegState(KillSrc)` は「このレジスタの値はここで使い終わり」という印（kill フラグ）を付けます。レジスタの生存区間を追跡するパスが使う情報で、間違えると `-verify-machineinstrs` がエラーを出します。

## 擬似命令の展開

```cpp
bool Cpu0InstrInfo::expandPostRAPseudo(MachineInstr &MI) const {
  MachineBasicBlock &MBB = *MI.getParent();
  DebugLoc DL = MI.getDebugLoc();

  // PseudoSDIV $ra, $rb, $rc  ->  div $rb, $rc ; mflo $ra
  auto ExpandHiLo = [&](unsigned Op, unsigned MoveOp) {
    BuildMI(MBB, MI, DL, get(Op))
        .add(MI.getOperand(1))
        .add(MI.getOperand(2));
    BuildMI(MBB, MI, DL, get(MoveOp)).add(MI.getOperand(0));
    MI.eraseFromParent();
    return true;
  };

  switch (MI.getOpcode()) {
  default:
    return false;
  case Cpu0::RetLR: {
    MachineInstrBuilder MIB =
        BuildMI(MBB, MI, DL, get(Cpu0::RET)).addReg(Cpu0::LR);
    MIB.copyImplicitOps(MI);
    MI.eraseFromParent();
    return true;
  }
  case Cpu0::PseudoSDIV:
    return ExpandHiLo(Cpu0::DIV, Cpu0::MFLO);
  case Cpu0::PseudoUREM:
    return ExpandHiLo(Cpu0::DIVu, Cpu0::MFHI);
  ...
  }
}
```

レジスタ割り付けの後に 1 度だけ呼ばれ、td で定義した擬似命令を実命令に置き換えます。Cpu0 の擬似命令は 2 種類です。

| 擬似命令 | 展開後 | なぜ擬似命令にするか |
|---|---|---|
| `RetLR` | `ret $lr` | 「復帰」という意味だけを持つ、オペランドなしの命令として扱いたい |
| `PseudoSDIV` など | `div` + `mflo` など | 結果が `HI`／`LO` に入るという事情を、命令選択とレジスタ割り付けから隠したい |

`RetLR` の `copyImplicitOps(MI)` は重要です。`RetLR` には「戻り値レジスタ `$v0` を使う」という暗黙のオペランドが付いています（`LowerReturn()` で付けたもの）。これを新しい命令に引き継がないと、「`$v0` への代入は誰にも使われていない」と判断されて消されてしまうことがあります。

## 分岐の解析と付け替え

LLVM は基本ブロックの並び順を最適化します（よく実行される経路が直線になるように、など）。並べ替えると、分岐の付け替えが必要になります。

```
  並べ替え前                    並べ替え後
  A:  beq x, y, C               A:  bne x, y, B      ← 条件を反転
  B:  ...                       C:  ...              ← A の直後に移動
      jmp D                         jmp D
  C:  ...                       B:  ...
```

このために、ターゲットは 4 つの関数を実装します。

### `analyzeBranch()`: ブロック末尾の分岐を読み取る

```cpp
bool Cpu0InstrInfo::analyzeBranch(MachineBasicBlock &MBB,
                                  MachineBasicBlock *&TBB,
                                  MachineBasicBlock *&FBB,
                                  SmallVectorImpl<MachineOperand> &Cond,
                                  bool AllowModify) const;
```

ブロック末尾の分岐を解析し、次のいずれかの形で報告します。解析できなければ `true` を返します（その場合、LLVM はそのブロックの分岐に手を付けません）。

| ブロックの末尾 | TBB | FBB | Cond |
|---|---|---|---|
| 分岐なし（次のブロックへ落ちる） | null | null | 空 |
| `jmp X` | X | null | 空 |
| `beq a, b, X` | X | null | `{BEQ, a, b}` |
| `beq a, b, X` + `jmp Y` | X | Y | `{BEQ, a, b}` |
| `ret`、`jr` など | — | — | —（`true` を返す） |

`Cond` の中身はターゲットが自由に決められます。Cpu0 では「分岐命令のオペコード、比較する 2 つのレジスタ」の 3 要素にしています。

### `insertBranch()`／`removeBranch()`／`reverseBranchCondition()`

```cpp
// 条件を反転する: beq <-> bne
bool Cpu0InstrInfo::reverseBranchCondition(
    SmallVectorImpl<MachineOperand> &Cond) const {
  Cond[0].setImm(Cond[0].getImm() == Cpu0::BEQ ? Cpu0::BNE : Cpu0::BEQ);
  return false;
}
```

`insertBranch()` は `analyzeBranch()` の逆で、`TBB`／`FBB`／`Cond` から分岐命令を作ります。`removeBranch()` は末尾の分岐を取り除きます。

どちらも、追加・削除した命令のバイト数を `BytesAdded`／`BytesRemoved` で報告します。後述の `BranchRelaxation` がこの値でブロックの大きさを管理しているので、`getInstSizeInBytes()` と同じ数え方（遅延スロットの `nop` 込み）で報告する必要があります。

Cpu0 の条件分岐は `beq` と `bne` しか無いので、反転はオペコードの入れ替えだけです。大小比較の分岐は「`slt` + `bne`／`beq`」になっており、`slt` の部分は分岐ではなく普通の演算なので、反転の対象は `bne`／`beq` だけで済みます。これは MIPS 系の設計の利点です（フラグレジスタ方式の cpu032I だと、条件コードの反転表が必要になります）。

これらを実装しなくてもコード生成は動きますが、無駄な `jmp` が残ります。実装すると、たとえば次のようなループの出力が改善されます。

```
# analyzeBranch なし                # analyzeBranch あり
.LBB0_1:                            .LBB0_1:
    ...                                 ...
    bne  $t9, $zero, .LBB0_1            bne  $t9, $zero, .LBB0_1
    nop                                 nop
    jmp  .LBB0_2                    # (jmp が消え、次のブロックへ落ちる)
.LBB0_2:
```

## 届かない分岐: BranchRelaxation

`beq`／`bne` のオフセットは 16 ビット（±32KB）です。関数が大きくなると届かなくなります。Swift はジェネリクスの特殊化やインライン化で大きな関数ができやすいので、対策が必要です。

LLVM には、この問題を解決する汎用パス `BranchRelaxation` があります。`Cpu0PassConfig::addPreEmitPass()` で有効にしています。このパスは各ブロックのアドレスを計算し、届かない条件分岐を次のように書き換えます。

```
    beq  a, b, far_label        →       bne  a, b, .Lskip     ← 条件を反転して近くへ
    nop                                 nop
                                        jmp  far_label        ← ±8MB 届く (遅延スロットなし)
                                    .Lskip:
```

ターゲットが実装するのは次の 3 つです（書き換え自体には、上の `reverseBranchCondition()` などが使われます）。

```cpp
unsigned Cpu0InstrInfo::getInstSizeInBytes(const MachineInstr &MI) const {
  if (MI.isMetaInstruction())    // デバッグ情報などは機械語にならない
    return 0;
  // 遅延スロットを持つ命令には、最後に nop が付け足される。
  // その分を先取りして数えておく。
  if (MI.hasDelaySlot() && !MI.isBundledWithSucc())
    return MI.getDesc().getSize() + 4;
  return MI.getDesc().getSize();  // td の Size (通常の命令は 4)
}

bool Cpu0InstrInfo::isBranchOffsetInRange(unsigned BranchOpc,
                                          int64_t BrOffset) const {
  switch (BranchOpc) {
  case Cpu0::BEQ:
  case Cpu0::BNE:
    return isInt<16>(BrOffset - 4);   // 基準は次の命令なので 4 を引く
  case Cpu0::JMP:
    return isInt<24>(BrOffset - 4);
  ...
  }
}
```

`jmp` も届かない場合（±8MB を超える）は、レジスタ経由の間接分岐に書き換える `insertIndirectBranch()` が必要ですが、実装していません。メモリが 16MB なので起こらないためです。

## 遅延スロット: `Cpu0DelaySlotFiller.cpp`

Cpu0 の `jmp` 以外の分岐命令（`jsub`、`jalr`、`ret`、`beq`、`bne`）は、分岐先に移る前に**直後の 1 命令を必ず実行します**（[01 章](01-cpu0-isa.md#分岐と遅延スロット)）。コンパイラは、その位置（遅延スロット）に実行されても害の無い命令を置かなければなりません。

このプロジェクトでは、最も単純な方法として、常に `nop` を置きます。

```
	jsub	foo
	nop                 ← 遅延スロット
	addu	$s0, $v0, $zero
```

### td での宣言

遅延スロットを持つ命令には、td で印を付けます。

```tablegen
let isCall = 1, hasDelaySlot = 1, Defs = [LR] in {
  def JSUB : FJ<0x3b, (outs), (ins calltarget:$addr), "jsub\t$addr", []>;
  ...
}
```

`hasDelaySlot` を付けても、LLVM が自動で何かをしてくれるわけではありません。C++ 側から `MI.hasDelaySlot()` で問い合わせられるようになるだけです。

### nop を挿入するパス

LLVM のコード生成は「パス」（関数を受け取って書き換える処理）の列です。ターゲットは独自のパスを書いて、好きな位置に差し込めます。`Cpu0DelaySlotFiller` は、このプロジェクトで唯一の自作パスです。

```cpp
bool Cpu0DelaySlotFiller::runOnMachineFunction(MachineFunction &MF) {
  const TargetInstrInfo *TII = MF.getSubtarget().getInstrInfo();
  bool Changed = false;

  for (MachineBasicBlock &MBB : MF) {
    for (MachineBasicBlock::instr_iterator I = MBB.instr_begin();
         I != MBB.instr_end(); ++I) {
      if (!I->hasDelaySlot())
        continue;

      // 直後に nop を挿入する
      BuildMI(MBB, std::next(I), I->getDebugLoc(), TII->get(Cpu0::NOP));

      // 分岐と nop を 1 つの束 (bundle) にまとめる
      MIBundleBuilder(MBB, I, std::next(I, 2));

      ++I; // 挿入した nop を飛ばす
      Changed = true;
    }
  }
  return Changed;
}
```

`MachineFunctionPass` を継承して `runOnMachineFunction()` を実装するのが、パスの基本形です。

**束（bundle）にする理由**: LLVM には「分岐命令（terminator）は基本ブロックの末尾にまとまっていなければならない」という決まりがあります。`beq` の後ろに `nop` を置くと、「分岐の後ろに普通の命令がある」ことになり、`-verify-machineinstrs` がエラーにします。そこで分岐と `nop` を束ね、他のパスからは 1 つの命令に見えるようにします。

束になった命令は、`Cpu0AsmPrinter::emitInstruction()` が中身を順に出力します（[06 章](06-codegen.md)では省略していましたが、実際のコードは束の中をループしています）。

### 実行する位置

```cpp
void Cpu0PassConfig::addPreEmitPass() {
  addPass(&BranchRelaxationPassID);
  addPass(createCpu0DelaySlotFillerPass());   // 必ず最後
}
```

このパスは**一番最後**に実行します。後ろに命令を並べ替えるパスがあると、分岐と `nop` が離れてしまうからです。

ここで問題になるのが、直前の `BranchRelaxation` です。`BranchRelaxation` は命令のサイズを足し合わせて分岐の距離を計算しますが、その時点ではまだ `nop` が入っていません。そこで `getInstSizeInBytes()` が、遅延スロットを持つ命令を「`nop` 込みの 8 バイト」と答えるようにしてあります（上のコード）。

### 遅延スロットを活用する最適化

本来、遅延スロットは「分岐で無駄になるはずの 1 命令分を有効に使う」ための仕組みです。分岐の前にある命令を遅延スロットに移せば、`nop` が要らなくなります。

```
	addiu	$a0, $zero, 5            jsub	foo
	jsub	foo               →      addiu	$a0, $zero, 5    ← 遅延スロットで実行
	nop
```

ただし「移しても結果が変わらない命令」を探す必要があります（分岐条件が使うレジスタを書き換えない、など）。MIPS や Sparc のバックエンド（`MipsDelaySlotFiller.cpp`、`Sparc/DelaySlotFiller.cpp`）がこれを行っているので、発展課題として取り組む場合の手本になります。

## 確認

擬似命令の展開の前後を見比べます。

```console
$ cat > t.ll <<'EOF'
define i32 @f(i32 %a, i32 %b) {
  %r = sdiv i32 %a, %b
  ret i32 %r
}
EOF
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf \
    -print-before=postrapseudos -print-after=postrapseudos t.ll -o /dev/null
```

```
# 展開前
  $v0 = PseudoSDIV killed $a0, killed $a1, implicit-def dead $hi, implicit-def dead $lo
  RetLR implicit $v0

# 展開後
  DIV killed $a0, killed $a1, implicit-def $hi, implicit-def $lo
  $v0 = MFLO implicit $lo
  RET $lr, implicit $v0
```

この時点では、まだ `RET` の後ろに `nop` はありません。遅延スロットは最後のパスで埋められます。

BranchRelaxation は、わざと大きな関数を作ると動作を確認できます。

```console
$ cat > big.c <<'EOF'
volatile int sink;
int f(int x) {
  if (x) {
#define A sink = 1; sink = 2; sink = 3; sink = 4;
#define B A A A A A A A A A A
#define C B B B B B B B B B B
#define D C C C C C C C C C C
    D D D
  }
  return x;
}
EOF
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -O1 -c big.c -o big.o
$ build/llvm/bin/llvm-objdump -d big.o | head -12
00000000 <f>:
       0: 08 00 40 38  	bne	$a0, $zero, 8 <f+0xc>
       4: 00 00 00 00  	nop
       8: 98 bb 00 36  	jmp	48024 <f+0xbba4>
       c: 00 00 20 0f  	lui	$v0, 0
       ...
```

本来は `beq $a0, $zero, <関数の末尾>` の 1 命令（と遅延スロットの `nop`）で済むところですが、分岐先が 48KB 先で届かないため、「条件を反転した `bne` で `jmp` を飛び越える」形に書き換えられています。`bne` には遅延スロットの `nop` が付き、`jmp` には付いていないことにも注目してください。`-mllvm -debug-only=branch-relaxation` を付けると、パスの動作ログが出ます。

## 手で書くときのヒント

- 必須なのは `copyPhysReg`、`storeRegToStackSlot`、`loadRegFromStackSlot`、`expandPostRAPseudo`（擬似命令があれば）です。分岐関係は後から足せます。
- `analyzeBranch()` は、解析に自信が無い形のときは `true`（解析できない）を返すのが安全です。間違った情報を返すと、分岐が壊れたコードが黙って生成されます。
- 遅延スロットのような「後から命令が増える」仕組みを入れるときは、命令のサイズを答える関数（`getInstSizeInBytes()`、`insertBranch()` の `BytesAdded`）を全て揃えて直す必要があります。このプロジェクトでも `insertBranch()` の修正を忘れ、大きな関数でだけ `BranchRelaxation` が落ちる、という問題を踏みました（回帰テスト `llvm/test/CodeGen/Cpu0/branch-relax.ll`）。
- `analyzeBranch()` と `insertBranch()` は対になっています。「解析した結果を挿入し直すと元に戻る」ことを意識して書くと間違いが減ります。
