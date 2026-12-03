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

**確認**: 引数が 3 つの関数を、命令選択の直後（`-stop-after=finalize-isel`）で止めて見ます。`liveins` に `a0`／`a1` と仮想レジスタの対応が登録され、3 つ目の引数が `%fixed-stack.0`（オフセット 0）からのロードになっていれば、書いたとおりに動いています。

```console
$ scripts/build-llvm.sh llc
$ cat t.ll
define i32 @f(i32 %a, i32 %b, i32 %c) {
  %t = add i32 %a, %b
  %r = add i32 %t, %c
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o -
liveins:
  - { reg: '$a0', virtual-reg: '%0' }
  - { reg: '$a1', virtual-reg: '%1' }
fixedStack:
  - { id: 0, type: default, offset: 0, size: 4, alignment: 8, stack-id: default,
    %1:cpuregs = COPY $a1
    %0:cpuregs = COPY $a0
    %2:cpuregs = ADDu %0, %1
    %3:cpuregs = LD %fixed-stack.0, 0 :: (load (s32) from %fixed-stack.0, align 8)
    %4:cpuregs = ADDu killed %2, killed %3
    $v0 = COPY %4
    RetLR implicit $v0
```

（出力は関係する行だけを抜粋しています。以降も、MIR は命令の行、アセンブリはラベルと命令の行だけを載せます。）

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

**確認**: 受け取る側は、`va_start` が書き込むアドレスを見ます。次の関数はフレームが 4 バイトなので、`$sp + 8` は「関数に入った時点の `sp` + 4」、つまり固定引数 `n`（オフセット 0）の直後を指しています。

```console
$ cat t.ll
declare void @llvm.va_start(ptr)
define i32 @first(i32 %n, ...) {
  %ap = alloca ptr
  call void @llvm.va_start(ptr %ap)
  %p = load ptr, ptr %ap
  %v = load i32, ptr %p
  ret i32 %v
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
first:
	addiu	$sp, $sp, -4
	addiu	$v0, $sp, 8
	st	$v0, 0($sp)
	ld	$v0, 8($sp)
	addiu	$sp, $sp, 4
	ret	$lr
	nop
```

渡す側は、可変長引数の関数に `i64` を渡してみます。固定引数の `1` が `0($sp)` に置かれ（レジスタは使われない）、`i64` の 2 ワードが 4 を飛ばして `8($sp)` と `12($sp)` に置かれていれば、8 バイト境界の規則が効いています。

```console
$ cat t.ll
declare void @vf(i32, ...)
define void @g(i64 %x) {
  call void (i32, ...) @vf(i32 1, i64 %x)
  ret void
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
g:
	addiu	$sp, $sp, -24
	st	$lr, 20($sp)
	st	$a1, 12($sp)
	st	$a0, 8($sp)
	addiu	$v0, $zero, 1
	st	$v0, 0($sp)
	jsub	vf
	nop
	ld	$lr, 20($sp)
	addiu	$sp, $sp, 24
	ret	$lr
	nop
```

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

**確認**: `LowerCall()` の 8 つの手順は、命令選択の直後の MIR にほぼそのままの順で現れます。見るのは、`ADJCALLSTACKDOWN`／`ADJCALLSTACKUP` の対（最初の数字がスタック渡しの引数の合計サイズ）、`sp` 相対の `ST`、引数レジスタへの `COPY` が `JSUB` の直前に並んでいること、`JSUB` に `implicit $a0, implicit $a1` とレジスタマスク（`csr` と表示されます）が付いていること、戻り値を `$v0` から取り出していること、です。

```console
$ cat t.ll
declare i32 @callee(i32, i32, i32, i32)
define i32 @caller(i32 %x) {
  %r = call i32 @callee(i32 %x, i32 2, i32 3, i32 4)
  %s = add i32 %r, %x
  ret i32 %s
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o -
    %0:cpuregs = COPY $a0
    ADJCALLSTACKDOWN 8, 0, implicit-def dead $sp, implicit $sp
    %1:cpuregs = COPY $sp
    %2:cpuregs = ADDiu $zero, 4
    ST killed %2, %1, 4 :: (store (s32))
    %3:cpuregs = ADDiu $zero, 3
    ST killed %3, %1, 0 :: (store (s32))
    %4:cpuregs = ADDiu $zero, 2
    $a0 = COPY %0
    $a1 = COPY %4
    JSUB @callee, csr, implicit-def dead $lr, implicit $a0, implicit $a1, implicit-def $sp, implicit-def $v0
    ADJCALLSTACKUP 8, 0, implicit-def dead $sp, implicit $sp
    %5:cpuregs = COPY $v0
    %6:cpuregs = ADDu %5, %0
    $v0 = COPY %6
    RetLR implicit $v0
```

呼び出しの後でも使う `%x`（`%0`）がどのレジスタに置かれるかは、最終的なアセンブリで分かります（章末の[まとめて確認する](#まとめて確認する)の出力では `s0` です）。関数ポインタ経由の呼び出しは、呼び出し先がレジスタに入って `JALR` になります。

```console
$ cat t.ll
define i32 @ind(ptr %f) {
  %r = call i32 %f(i32 7)
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o - | grep JALR
    JALR %0, csr, implicit-def dead $lr, implicit $a0, implicit-def $sp, implicit-def $v0
```

### 戻り値が収まらないとき

```cpp
bool Cpu0TargetLowering::CanLowerReturn(...) const {
  SmallVector<CCValAssign, 16> RVLocs;
  CCState CCInfo(CallConv, IsVarArg, MF, RVLocs, Context);
  return CCInfo.CheckReturn(Outs, RetCC_Cpu0);
}
```

戻り値がレジスタ 4 本に収まらない場合、`CanLowerReturn()` が `false` を返します。すると LLVM が自動的に、関数を「隠しポインタ引数（sret）経由で返す」形に書き換えてくれます。バックエンド側は特別な処理を書く必要がありません。

**確認**: 4 ワードと 5 ワードの構造体を返す関数を並べて、境界の両側を見ます。4 ワードは `v0`, `v1`, `a0`, `a1` で返り（`a0` は初めから `%a` が入っているので命令がありません）、5 ワードは `a0` で渡された隠しポインタの指す先への `st` になります（本来の引数 `%a` は `a1` にずれています）。

```console
$ cat t.ll
define { i32, i32, i32, i32 } @four(i32 %a) {
  %1 = insertvalue { i32, i32, i32, i32 } poison, i32 %a, 0
  %2 = insertvalue { i32, i32, i32, i32 } %1, i32 %a, 1
  %3 = insertvalue { i32, i32, i32, i32 } %2, i32 %a, 2
  %4 = insertvalue { i32, i32, i32, i32 } %3, i32 %a, 3
  ret { i32, i32, i32, i32 } %4
}
define { i32, i32, i32, i32, i32 } @five(i32 %a) {
  %1 = insertvalue { i32, i32, i32, i32, i32 } poison, i32 %a, 0
  %2 = insertvalue { i32, i32, i32, i32, i32 } %1, i32 %a, 1
  %3 = insertvalue { i32, i32, i32, i32, i32 } %2, i32 %a, 2
  %4 = insertvalue { i32, i32, i32, i32, i32 } %3, i32 %a, 3
  %5 = insertvalue { i32, i32, i32, i32, i32 } %4, i32 %a, 4
  ret { i32, i32, i32, i32, i32 } %5
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
four:
	addu	$v0, $a0, $zero
	addu	$v1, $a0, $zero
	addu	$a1, $a0, $zero
	ret	$lr
	nop
five:
	st	$a1, 16($a0)
	st	$a1, 12($a0)
	st	$a1, 8($a0)
	st	$a1, 4($a0)
	st	$a1, 0($a0)
	ret	$lr
	nop
```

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

**確認**: ローカル変数と関数呼び出しのある関数をコンパイルし、先頭と末尾を見ます。`sp` の調整が保存命令（`st $lr` など）より前にあること、末尾では逆順に復帰してから同じ量だけ `sp` を戻していることを確かめます。

```console
$ cat t.ll
declare void @use(ptr)
define i32 @local(i32 %x) {
  %buf = alloca [4 x i32]
  call void @use(ptr %buf)
  %p = getelementptr i32, ptr %buf, i32 2
  %v = load i32, ptr %p
  %r = add i32 %v, %x
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
local:
	addiu	$sp, $sp, -24
	st	$lr, 20($sp)
	st	$s0, 16($sp)
	addu	$s0, $a0, $zero
	addiu	$a0, $sp, 0
	jsub	use
	nop
	ld	$v0, 8($sp)
	addu	$v0, $v0, $s0
	ld	$s0, 16($sp)
	ld	$lr, 20($sp)
	addiu	$sp, $sp, 24
	ret	$lr
	nop
```

この `t.ll` は、以降の 2 つの節の確認でも使います。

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

**確認**: 同じ `t.ll` を `-frame-pointer=all` 付きでコンパイルすると、`DisableFramePointerElim()` が真になり、フレームポインタを使うコードになります。`fp` の退避が増え、保存命令が全て済んだ後に `fp = sp` が入り、ローカル変数へのアクセスが `fp` 相対に変わり、末尾で `sp = fp` としてから復帰していれば正しく動いています。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -frame-pointer=all t.ll -o -
local:
	addiu	$sp, $sp, -32
	st	$lr, 28($sp)
	st	$fp, 24($sp)
	st	$s0, 20($sp)
	addu	$fp, $sp, $zero
	addu	$s0, $a0, $zero
	addiu	$a0, $fp, 4
	jsub	use
	nop
	ld	$v0, 12($fp)
	addu	$v0, $v0, $s0
	addu	$sp, $fp, $zero
	ld	$s0, 20($sp)
	ld	$fp, 24($sp)
	ld	$lr, 28($sp)
	addiu	$sp, $sp, 32
	ret	$lr
	nop
```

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

**確認**: PEI の前後の MIR を表示して見比べます（同じ `t.ll` を使います）。PEI の後の `Frame Objects` に出る `SP-24` などが `getObjectOffset()` の値です。`%buf`（`fi#0`）は -24 で、フレームは 24 バイトなので、`%stack.0.buf, 8` は -24 + 24 + 8 = 8 から `$sp, 8` になります。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf \
    -print-before=prologepilog -print-after=prologepilog t.ll -o /dev/null
# *** IR Dump Before Prologue/Epilogue Insertion & Frame Finalization (prologepilog) ***:
  $a0 = ADDiu %stack.0.buf, 0
  $v0 = LD %stack.0.buf, 8 :: (dereferenceable load (s32) from %ir.p)
# *** IR Dump After Prologue/Epilogue Insertion & Frame Finalization (prologepilog) ***:
Frame Objects:
  fi#0: size=16, align=4, at location [SP-24]
  fi#1: size=4, align=4, at location [SP-4]
  fi#2: size=4, align=4, at location [SP-8]
  $sp = frame-setup ADDiu $sp, -24
  ST killed $lr, $sp, 20
  ST killed $s0, $sp, 16
  $a0 = ADDiu $sp, 0
  $v0 = LD $sp, 8 :: (dereferenceable load (s32) from %ir.p)
```

PEI が挿入した `lr`／`s0` の保存命令（`fi#1`／`fi#2`）も、同じ計算で `20`／`16` になっています。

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

**確認**: 100000 バイトの配列をスタックに置きます。`lr` の退避場所はフレームの一番上（オフセット 100004 = 0x186a4）になるので、`lui $at, 1`／`ori $at, $at, 34468`（1 × 65536 + 34468 = 100004）でアドレスを作ってから `0($at)` に保存していれば正しく動いています。`sp` に近い `%x` は、通常どおり `0($sp)` で読めています。

```console
$ cat t.ll
declare void @use(ptr)
define i32 @big() {
  %buf = alloca [100000 x i8]
  %x = alloca i32
  call void @use(ptr %x)
  call void @use(ptr %buf)
  %v = load i32, ptr %x
  ret i32 %v
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
big:
	lui	$at, 65534
	ori	$at, $at, 31064
	addu	$sp, $sp, $at
	lui	$at, 1
	ori	$at, $at, 34468
	addu	$at, $sp, $at
	st	$lr, 0($at)
	addiu	$a0, $sp, 0
	jsub	use
	nop
	addiu	$a0, $sp, 4
	jsub	use
	nop
	ld	$v0, 0($sp)
	lui	$at, 1
	ori	$at, $at, 34468
	addu	$at, $sp, $at
	ld	$lr, 0($at)
	lui	$at, 1
	ori	$at, $at, 34472
	addu	$sp, $sp, $at
	ret	$lr
	nop
```

先頭と末尾の 3 命令は、16 ビットに収まらない量の `sp` の調整です（`emitPrologue()` が使う `adjustStackPtr()` も、同じように `at` を使います）。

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

**確認**: スタック渡しの引数が 3 つある呼び出しを、固定長の `alloca` の関数と可変長の `alloca` の関数に書いて比べます。`fixed` では `sp` が動くのはプロローグとエピローグだけで、引数領域（12 バイト）はフレームの 24 バイトに含まれています。`dynamic` では `jsub` の前後に `addiu $sp, $sp, -16`／`addiu $sp, $sp, 16` が入ります（12 をスタックのアラインメントの 8 に切り上げて 16）。

```console
$ cat t.ll
declare void @use5(ptr, i32, i32, i32, i32)
define void @dynamic(i32 %n) {
  %buf = alloca i8, i32 %n
  call void @use5(ptr %buf, i32 1, i32 2, i32 3, i32 4)
  ret void
}
define void @fixed() {
  %buf = alloca [8 x i8]
  call void @use5(ptr %buf, i32 1, i32 2, i32 3, i32 4)
  ret void
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
dynamic:
	addiu	$sp, $sp, -8
	st	$lr, 4($sp)
	st	$fp, 0($sp)
	addu	$fp, $sp, $zero
	addiu	$v0, $a0, 7
	addiu	$v1, $zero, -8
	and	$v0, $v0, $v1
	subu	$a0, $sp, $v0
	addu	$sp, $a0, $zero
	addiu	$sp, $sp, -16
	addiu	$v0, $zero, 4
	st	$v0, 8($sp)
	addiu	$v0, $zero, 3
	st	$v0, 4($sp)
	addiu	$v0, $zero, 2
	st	$v0, 0($sp)
	addiu	$a1, $zero, 1
	jsub	use5
	nop
	addiu	$sp, $sp, 16
	addu	$sp, $fp, $zero
	ld	$fp, 0($sp)
	ld	$lr, 4($sp)
	addiu	$sp, $sp, 8
	ret	$lr
	nop
fixed:
	addiu	$sp, $sp, -24
	st	$lr, 20($sp)
	addiu	$v0, $zero, 4
	st	$v0, 8($sp)
	addiu	$v0, $zero, 3
	st	$v0, 4($sp)
	addiu	$v0, $zero, 2
	st	$v0, 0($sp)
	addiu	$a0, $sp, 12
	addiu	$a1, $zero, 1
	jsub	use5
	nop
	ld	$lr, 20($sp)
	addiu	$sp, $sp, 24
	ret	$lr
	nop
```

`dynamic` は[フレームポインタ](#フレームポインタ)の `hasVarSizedObjects()` の確認にもなっています。`-frame-pointer=all` を付けていないのに `fp` が使われ、`sp` が動いた後でも `sp = fp` で元に戻せています。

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

**確認**: 生成された一覧は `llvm-tblgen` で見られます（`tblgen` は [04 章](04-tablegen.md#書き換えたら確かめる)で定義したシェル関数です）。

```console
$ tblgen -gen-register-info | grep 'SaveList\[\]'
static const MCPhysReg CSR_SaveList[] = { Cpu0::LR, Cpu0::FP, Cpu0::S1, Cpu0::S0, 0 };
static const MCPhysReg CSR_SwiftError_SaveList[] = { Cpu0::LR, Cpu0::FP, Cpu0::S0, 0 };
```

動作は、呼び出しをまたいで 3 つの値を保持する関数で確かめます。値の置き場所として `s0`, `s1`, `fp` が使われ、使ったレジスタと `lr` だけがプロローグで退避されていれば、一覧と `getReservedRegs()` が意図どおりに働いています。

```console
$ cat t.ll
declare i32 @ext()
declare i32 @use4(i32, i32, i32, i32)
define i32 @keep3() {
  %x = call i32 @ext()
  %y = call i32 @ext()
  %z = call i32 @ext()
  %w = call i32 @ext()
  %r = call i32 @use4(i32 %x, i32 %y, i32 %z, i32 %w)
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
keep3:
	addiu	$sp, $sp, -24
	st	$lr, 20($sp)
	st	$fp, 16($sp)
	st	$s1, 12($sp)
	st	$s0, 8($sp)
	jsub	ext
	nop
	addu	$s0, $v0, $zero
	jsub	ext
	nop
	addu	$s1, $v0, $zero
	jsub	ext
	nop
	addu	$fp, $v0, $zero
	jsub	ext
	nop
	...
```

`-frame-pointer=all` を付けると `fp` が予約されるので、3 つ目の値はレジスタに置けなくなり、スタックへの退避（`st $v0, 12($fp)`）に変わります。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -frame-pointer=all t.ll -o - | grep -A2 'jsub.*ext'
	jsub	ext
	nop
	st	$v0, 12($fp)
	jsub	ext
	nop
	addu	$s1, $v0, $zero
	jsub	ext
	nop
	addu	$s0, $v0, $zero
	jsub	ext
	nop
	st	$v0, 4($sp)
```

## まとめて確認する

個々の節の確認が済んだら、引数渡し・保存レジスタ・プロローグ／エピローグが組み合わさった結果を、C から通して見ます。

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

PEI の前後の状態を見る方法は、[フレームインデックスの解決](#フレームインデックスの解決-eliminateframeindex)の確認を参照してください。

回帰テストのうち、この章に対応するのは `call.ll` と `frame.ll` です。`-verify-machineinstrs` 付きで実行されるので、kill フラグや暗黙のオペランドの間違いも検出できます。

```console
$ L=swift-project/llvm-project/llvm
$ build/llvm/bin/llvm-lit $L/test/CodeGen/Cpu0/call.ll $L/test/CodeGen/Cpu0/frame.ll
Total Discovered Tests: 2
  Passed: 2 (100.00%)
```

`examples/c/test.c` は、スタック渡しの引数、可変長引数、構造体の値渡し・値返し、16 ビットを超えるフレームなどを実際に実行して確かめるテストです。呼出規約の間違いは実行して初めて分かることが多いので、最後にシミュレータで動かします（ランタイムとシミュレータのビルドは [10 章](10-runtime-simulator.md)）。

```console
$ scripts/cpu0-cc -O0 -o test.elf examples/c/test.c
$ sim/.build/release/cpu0sim test.elf
...
ok   big frame
ok   malloc
printf: -42 42 beef str ! 00042 -1234567890123
ALL PASSED (0 failures)
```

`-O0` と `-O2` の両方で試すと、スタックを多く使うコードとレジスタを多く使うコードの両方を通せます（`scripts/run-tests.sh` はこれを自動で行います）。

## 手で書くときのヒント

- 最初は「引数なし・戻り値なし・呼び出しなし」の関数から始め、`LowerReturn` → `LowerFormalArguments`（レジスタ渡しのみ）→ `LowerCall` → スタック渡し、の順に足していくと進めやすいです。
- 呼出規約のバグは、コンパイルは通るのに実行結果がおかしい、という形で現れます。シミュレータの `-t`（トレース）で、呼び出しの前後のレジスタとスタックを追うのが確実です。
- `byval` や可変長引数は後回しにできます。`printf` を使わなければ可変長引数は不要ですし、構造体をポインタで渡せば `byval` も不要です。
