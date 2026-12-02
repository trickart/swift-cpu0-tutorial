# 07. 呼出規約とスタックフレーム

関数呼び出しまわりは、バックエンドの中で最も手書きのコードが多い部分です。関わるのは次のファイルです。

| ファイル | 役割 |
|---|---|
| `Cpu0CallingConv.td` | 引数・戻り値をどこに置くかの規則 |
| `Cpu0ISelLowering.cpp` | 規則に従って SelectionDAG を組み立てる |
| `Cpu0FrameLowering.cpp` | プロローグ／エピローグ |
| `Cpu0RegisterInfo.cpp` | 保存レジスタの一覧、フレームインデックスの解決 |

呼出規約そのもの（どのレジスタを使うか）は [01 章](01-cpu0-isa.md#呼出規約abi)にまとめてあります。この章は実装の話です。

## 3 つのフック

`TargetLowering` には、関数呼び出しに関する 3 つの仮想関数があります。

| 関数 | 呼ばれるとき | やること |
|---|---|---|
| `LowerFormalArguments()` | 関数の先頭 | 引数をレジスタ／スタックから取り出す |
| `LowerCall()` | `call` 命令 | 引数を置き、呼び出し、戻り値を取り出す |
| `LowerReturn()` | `ret` 命令 | 戻り値をレジスタに置いて復帰する |

どれも「(1) `CCState` に規則を実行させて置き場所の表を作る → (2) 表に従って DAG のノードを作る」という 2 段階になっています。

```cpp
SmallVector<CCValAssign, 16> ArgLocs;
CCState CCInfo(CallConv, IsVarArg, MF, ArgLocs, *DAG.getContext());
CCInfo.AnalyzeFormalArguments(Ins, CC_Cpu0);     // (1)

for (const CCValAssign &VA : ArgLocs) {          // (2)
  if (VA.isRegLoc()) { ... } else { ... }
}
```

`CC_Cpu0` は `Cpu0CallingConv.td` から生成された関数です。`CCValAssign` は「i 番目の値は、レジスタ X に」または「スタックのオフセット N に」という対応を表します。

## 引数を受け取る: `LowerFormalArguments()`

```cpp
for (const CCValAssign &VA : ArgLocs) {
  SDValue ArgValue;
  if (VA.isRegLoc()) {
    // レジスタ渡し: 物理レジスタを仮想レジスタにコピーして使う
    Register VReg = RegInfo.createVirtualRegister(&Cpu0::CPURegsRegClass);
    RegInfo.addLiveIn(VA.getLocReg(), VReg);
    ArgValue = DAG.getCopyFromReg(Chain, DL, VReg, VA.getLocVT());
  } else {
    // スタック渡し: 呼び出し元のフレームにある値を読む
    int FI = MFI.CreateFixedObject(4, VA.getLocMemOffset(), true);
    SDValue FIN = DAG.getFrameIndex(FI, MVT::i32);
    ArgValue = DAG.getLoad(VA.getLocVT(), DL, Chain, FIN,
                           MachinePointerInfo::getFixedStack(MF, FI));
  }
  ...
  InVals.push_back(ArgValue);
}
```

- **レジスタ渡し**: `addLiveIn()` で「関数に入った時点で `a0` に値が入っている」と登録し、仮想レジスタにコピーします。物理レジスタのまま使い続けると、関数呼び出しなどで壊される可能性があるためです。
- **スタック渡し**: `CreateFixedObject(サイズ, オフセット, ...)` で、「関数に入った時点の `sp` + オフセット」という固定位置のオブジェクトを作ります。これもフレームインデックスの一種です（番号が負になります）。

### 可変長引数

```cpp
if (IsVarArg) {
  int FI = MFI.CreateFixedObject(4, CCInfo.getStackSize(), true);
  MF.getInfo<Cpu0MachineFunctionInfo>()->setVarArgsFrameIndex(FI);
}
```

Cpu0 では可変長引数の関数の引数は全てスタックにあるので、固定引数の直後（`CCInfo.getStackSize()`）が可変部分の先頭です。その位置を覚えておき、`va_start` で使います。

```cpp
SDValue Cpu0TargetLowering::LowerVASTART(SDValue Op, SelectionDAG &DAG) const {
  ...
  SDValue FI = DAG.getFrameIndex(FuncInfo->getVarArgsFrameIndex(), PtrVT);
  // va_list (単なるポインタ) に、可変部分の先頭アドレスを書き込む
  return DAG.getStore(Op.getOperand(0), DL, FI, Op.getOperand(1),
                      MachinePointerInfo(SV));
}
```

`va_arg` は `Expand` にしてあるので、LLVM が「ポインタの指す先を読み、ポインタを進める」というコードを生成してくれます。`long long` を読むときは、ポインタを 8 バイト境界に切り上げてから読みます。そのため、渡す側も `long long` を 8 バイト境界に置く必要があります。これが `Cpu0CallingConv.td` の次の規則です。

```tablegen
def CC_Cpu0_Stack : CallingConv<[
  // i64/double を分割した先頭ワードは 8 バイト境界に揃える
  CCIfType<[i32],
           CCIfSplit<CCIf<"ArgFlags.getNonZeroOrigAlign() == Align(8)",
                          CCAssignToStack<4, 8>>>>,
  CCAssignToStack<4, 4>
]>;
```

`CCIfSplit` は「分割された値の最初のパーツ」でだけ真になります。

## 関数を呼ぶ: `LowerCall()`

長い関数ですが、やっていることは順番に次の 8 つです。

1. **引数の置き場所を決める**（`AnalyzeCallOperands`）
2. **値渡しの構造体をコピーする**: `byval` 属性の付いた引数は、呼び出し側のスタックにコピーを作り、そのアドレスを渡します
3. **`CALLSEQ_START` を作る**: 呼び出しシーケンスの開始。スタックに積む引数の合計サイズを記録します
4. **引数を置く**: レジスタ渡しは `CopyToReg`、スタック渡しは `sp + オフセット` への `store`
5. **呼び出し先を決める**: 直接呼び出しなら `TargetGlobalAddress` にして `jsub` のオペランドに、そうでなければレジスタに入れて `jalr`
6. **`Cpu0ISD::CALL` ノードを作る**
7. **`CALLSEQ_END` を作る**
8. **戻り値を取り出す**（`AnalyzeCallResult` → `CopyFromReg`）

### Glue とレジスタマスク

```cpp
SDValue InGlue;
for (const auto &[Reg, Val] : RegsToPass) {
  Chain = DAG.getCopyToReg(Chain, DL, Reg, Val, InGlue);
  InGlue = Chain.getValue(1);
}
```

引数レジスタへのコピーと `call` の間に別の命令が入ると、引数レジスタが壊されるかもしれません。**Glue** は、ノード同士を「必ず隣り合わせに出力する」ように貼り付ける仕組みです。

```cpp
// 引数レジスタは「call が使う」と明示して、直前のコピーが消されないようにする
for (const auto &[Reg, Val] : RegsToPass)
  Ops.push_back(DAG.getRegister(Reg, Val.getValueType()));

// 呼び出しをまたいで保存されるレジスタのマスク
const uint32_t *Mask = TRI->getCallPreservedMask(MF, CallConv);
Ops.push_back(DAG.getRegisterMask(Mask));
```

**レジスタマスク**は「この呼び出しで値が保たれるレジスタ」の集合です。マスクに含まれないレジスタ（`v0`〜`t1`）は、呼び出しで壊れるものとして扱われます。レジスタ割り付けはこれを見て、呼び出しをまたいで生きている値を `s0`／`s1` に置くか、スタックに退避します。

### 戻り値が収まらないとき

```cpp
bool Cpu0TargetLowering::CanLowerReturn(...) const {
  SmallVector<CCValAssign, 16> RVLocs;
  CCState CCInfo(CallConv, IsVarArg, MF, RVLocs, Context);
  return CCInfo.CheckReturn(Outs, RetCC_Cpu0);
}
```

戻り値がレジスタ 4 本に収まらない場合、`CanLowerReturn()` が `false` を返します。すると LLVM が自動的に、関数を「隠しポインタ引数（sret）経由で返す」形に書き換えてくれます。バックエンド側は特別な処理を書く必要がありません。

## スタックフレーム

### フレームインデックス

コード生成の途中では、スタック上のオブジェクトは全て**フレームインデックス**（`<fi#0>` のような番号）で参照されます。

| 種類 | 作られる場所 | 番号 |
|---|---|---|
| ローカル変数（`alloca`） | IR から自動的に | 0 以上 |
| スピルスロット | レジスタ割り付け | 0 以上 |
| 保存レジスタの退避場所 | PrologEpilogInserter | 0 以上 |
| スタック渡しの引数 | `LowerFormalArguments()` の `CreateFixedObject` | 負 |

レジスタ割り付けが終わると、LLVM の共通パス **PrologEpilogInserter（PEI）** が次のことを行います。

1. 書き換えられる保存レジスタを調べ、退避場所を割り当てる（`determineCalleeSaves`）
2. 保存・復帰の命令を挿入する（`storeRegToStackSlot`／`loadRegFromStackSlot` を呼ぶ）
3. 全オブジェクトにオフセットを割り当て、フレームの大きさを決める
4. `emitPrologue()`／`emitEpilogue()` を呼ぶ
5. 全ての命令のフレームインデックスを `eliminateFrameIndex()` で置き換える

バックエンドが書くのは、太字ではなく**呼ばれる側の小さな関数**だけです。フレームのレイアウト計算は PEI がやってくれます。

### プロローグ: `emitPrologue()`

```cpp
void Cpu0FrameLowering::emitPrologue(MachineFunction &MF,
                                     MachineBasicBlock &MBB) const {
  ...
  uint64_t StackSize = MFI.getStackSize();
  if (StackSize == 0 && !hasFP(MF))
    return;

  // 1. フレームを確保: sp -= StackSize
  adjustStackPtr(MBB, MBBI, DL, -(int64_t)StackSize, MachineInstr::FrameSetup);

  if (!hasFP(MF))
    return;

  // 2. PEI が挿入済みの保存命令 (st $lr, ..($sp) など) を読み飛ばす
  std::advance(MBBI, MFI.getCalleeSavedInfo().size());

  // 3. fp = sp
  BuildMI(MBB, MBBI, DL, TII.get(Cpu0::ADDu), Cpu0::FP)
      .addReg(Cpu0::SP)
      .addReg(Cpu0::ZERO)
      .setMIFlag(MachineInstr::FrameSetup);
}
```

`emitPrologue()` が呼ばれた時点で、ブロックの先頭には PEI が挿入した保存命令が並んでいます。`sp` の調整はその**前**に、`fp` の設定は古い `fp` の保存が終わった**後**に入れる必要があるので、保存命令の数だけ読み飛ばしています。

`BuildMI(ブロック, 挿入位置, デバッグ位置, 命令, 出力レジスタ).addReg(...).addImm(...)` は、`MachineInstr` を作って挿入する定番の書き方です。

### フレームポインタ

```cpp
bool Cpu0FrameLowering::hasFPImpl(const MachineFunction &MF) const {
  const MachineFrameInfo &MFI = MF.getFrameInfo();
  return MF.getTarget().Options.DisableFramePointerElim(MF) ||
         MFI.hasVarSizedObjects() || MFI.isFrameAddressTaken();
}
```

通常はローカル変数に `sp` 相対でアクセスするので、フレームポインタは不要です。必要になるのは、可変長の `alloca` で実行中に `sp` が動く場合などです。Cpu0 ではプロローグの最後で `fp = sp` とするので、`fp` 基準でも `sp` 基準でもオフセットは同じになり、実装が単純になっています。

フレームポインタが不要な関数では、`fp` は普通の保存レジスタとしてレジスタ割り付けに使われます（`getReservedRegs()` で `hasFP` のときだけ予約）。

### フレームインデックスの解決: `eliminateFrameIndex()`

```cpp
bool Cpu0RegisterInfo::eliminateFrameIndex(MachineBasicBlock::iterator II,
                                           int SPAdj, unsigned FIOperandNum,
                                           RegScavenger *RS) const {
  ...
  int FrameIndex = MI.getOperand(FIOperandNum).getIndex();

  // getObjectOffset() は「関数に入った時点の sp」からのオフセット (負の値)。
  // プロローグで sp を StackSize だけ下げているので、その分を足す。
  int64_t Offset = MFI.getObjectOffset(FrameIndex) + MFI.getStackSize() +
                   MI.getOperand(FIOperandNum + 1).getImm();
  ...
  MI.getOperand(FIOperandNum).ChangeToRegister(FrameReg, /*isDef=*/false);
  MI.getOperand(FIOperandNum + 1).ChangeToImmediate(Offset);
  return false;
}
```

命令のオペランドを直接書き換えて、`ld $v0, <fi#2>, 0` を `ld $v0, $sp, 16` にします。

オフセットの計算を図にすると次のようになります。

```
                         getObjectOffset()
  関数に入った時点の sp ──► +0 ─────────────  スタック渡しの引数は +0, +4, ...
                            -4   lr の退避     (保存レジスタ・ローカル変数は負)
                            -8   s0 の退避
                            -12  ローカル変数
                            -16
  プロローグ後の sp ──────► -StackSize ─────

  sp からのオフセット = getObjectOffset() + StackSize
```

#### オフセットが 16 ビットに収まらない場合

```cpp
if (!isInt<16>(Offset)) {
  BuildMI(MBB, II, DL, TII.get(Cpu0::LUi), Cpu0::AT)
      .addImm((Offset >> 16) & 0xffff);
  BuildMI(MBB, II, DL, TII.get(Cpu0::ORi), Cpu0::AT)
      .addReg(Cpu0::AT)
      .addImm(Offset & 0xffff);
  BuildMI(MBB, II, DL, TII.get(Cpu0::ADDu), Cpu0::AT)
      .addReg(FrameReg)
      .addReg(Cpu0::AT, RegState::Kill);
  FrameReg = Cpu0::AT;
  Offset = 0;
}
```

ロード／ストアのオフセットは 16 ビットしかないので、大きな配列をスタックに置くと届かなくなります。その場合は `at` レジスタにアドレスを計算してから使います。`at` をレジスタ割り付けの対象から外して予約しているのは、このような「レジスタ割り付けが終わった後で作業レジスタが必要になる」場面のためです（予約しない場合は、空いているレジスタを探す「レジスタスカベンジャ」を使う必要があり、複雑になります）。

### 呼び出す関数への引数領域

```cpp
bool Cpu0FrameLowering::hasReservedCallFrame(const MachineFunction &MF) const {
  return !MF.getFrameInfo().hasVarSizedObjects();
}
```

スタック渡しの引数を置く領域は、通常、プロローグでまとめて確保します（関数内の全ての呼び出しのうち最大のサイズ分）。この場合、`CALLSEQ_START`／`CALLSEQ_END` から作られた `ADJCALLSTACKDOWN`／`ADJCALLSTACKUP` 擬似命令は単に削除されます。

可変長の `alloca` がある関数では、`alloca` で確保した領域が `sp` の直上に来るので、引数領域を固定しておけません。その場合は呼び出しのたびに `sp` を上下させます。

```cpp
MachineBasicBlock::iterator Cpu0FrameLowering::eliminateCallFramePseudoInstr(
    MachineFunction &MF, MachineBasicBlock &MBB,
    MachineBasicBlock::iterator I) const {
  if (!hasReservedCallFrame(MF)) {
    int64_t Amount = alignTo(I->getOperand(0).getImm(), getStackAlign());
    if (I->getOpcode() == Cpu0::ADJCALLSTACKDOWN)
      Amount = -Amount;
    adjustStackPtr(MBB, I, I->getDebugLoc(), Amount, MachineInstr::NoFlags);
  }
  return MBB.erase(I);
}
```

## 保存レジスタ: `Cpu0RegisterInfo.cpp`

```cpp
const MCPhysReg *
Cpu0RegisterInfo::getCalleeSavedRegs(const MachineFunction *MF) const {
  if (MF && usesSwiftError(*MF))
    return CSR_SwiftError_SaveList;
  return CSR_SaveList;
}

BitVector Cpu0RegisterInfo::getReservedRegs(const MachineFunction &MF) const {
  BitVector Reserved(getNumRegs());
  Reserved.set(Cpu0::ZERO);
  Reserved.set(Cpu0::AT);
  Reserved.set(Cpu0::SP);
  ...
  if (getFrameLowering(MF)->hasFP(MF))
    Reserved.set(Cpu0::FP);
  return Reserved;
}
```

`CSR_SaveList` は td の `def CSR : CalleeSavedRegs<(add LR, FP, S1, S0)>` から生成された配列です。`lr` を保存レジスタに含めているので、関数呼び出し（`jsub`／`jalr` は `Defs = [LR]`）を含む関数では、PEI が自動的に `lr` の退避と復帰を挿入します。

swifterror を使う関数で一覧を切り替えている理由は [11 章](11-swift.md)で説明します。

## 確認

スタックを使う関数をコンパイルして、プロローグとエピローグを確認します。

```c
int callee(int a, int b, int c, int d);
int caller(int x) { return callee(x, 2, 3, 4) + x; }
```

```console
$ build/llvm/bin/clang --target=cpu0el-none-none-elf -O2 -S -o - t.c
caller:
	addiu	$sp, $sp, -16        # フレーム確保
	st	$lr, 12($sp)         # lr を退避 (callee を呼ぶので)
	st	$s0, 8($sp)          # s0 を退避 (x を呼び出しの後まで保持するのに使う)
	addu	$s0, $a0, $zero      # x を s0 に
	addiu	$v0, $zero, 4
	st	$v0, 4($sp)          # 第 4 引数 → スタック
	addiu	$v0, $zero, 3
	st	$v0, 0($sp)          # 第 3 引数 → スタック
	addiu	$a1, $zero, 2        # 第 2 引数 → a1 (第 1 引数の x は a0 に入ったまま)
	jsub	callee
	nop                          # 遅延スロット
	addu	$v0, $v0, $s0
	ld	$s0, 8($sp)
	ld	$lr, 12($sp)
	addiu	$sp, $sp, 16
	ret	$lr
	nop                          # 遅延スロット
```

各段階を見るには次のようにします。

```console
# PEI の前: フレームインデックスのまま
$ llc -mtriple=cpu0el-none-none-elf -print-before=prologepilog t.ll -o /dev/null
# PEI の後: sp 相対に置き換わっている
$ llc -mtriple=cpu0el-none-none-elf -print-after=prologepilog t.ll -o /dev/null
```

`examples/c/test.c` は、スタック渡しの引数、可変長引数、構造体の値渡し・値返し、16 ビットを超えるフレームなどを実際に実行して確かめるテストです。

## 手で書くときのヒント

- 最初は「引数なし・戻り値なし・呼び出しなし」の関数から始め、`LowerReturn` → `LowerFormalArguments`（レジスタ渡しのみ）→ `LowerCall` → スタック渡し、の順に足していくと進めやすいです。
- 呼出規約のバグは、コンパイルは通るのに実行結果がおかしい、という形で現れます。シミュレータの `-t`（トレース）で、呼び出しの前後のレジスタとスタックを追うのが確実です。
- `byval` や可変長引数は後回しにできます。`printf` を使わなければ可変長引数は不要ですし、構造体をポインタで渡せば `byval` も不要です。
