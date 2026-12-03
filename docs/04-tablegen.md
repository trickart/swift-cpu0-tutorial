# 04. TableGen でターゲットを記述する

LLVM のバックエンドは、CPU の「データ」にあたる部分（レジスタの一覧、命令のビット配置、命令選択のパターンなど）を **TableGen** という専用言語（`.td` ファイル）で書きます。ビルド時に `llvm-tblgen` がこれを読み、C++ のコード（`.inc` ファイル）を生成します。

手書きの C++ は、生成された `.inc` を `#include` して、TableGen では表現しきれない部分だけを補います。この構造を先に理解しておくと、後の章が読みやすくなります。

## 何から何が生成されるか

`llvm/lib/Target/Cpu0/CMakeLists.txt` の `tablegen(...)` の行が、生成されるファイルの一覧です。

| 生成物 | 元になる記述 | 使う場所 | 内容 |
|---|---|---|---|
| `Cpu0GenRegisterInfo.inc` | `Cpu0RegisterInfo.td` | `Cpu0RegisterInfo.*`, `Cpu0MCTargetDesc.*` | レジスタの列挙値 `Cpu0::SP`、レジスタクラス |
| `Cpu0GenInstrInfo.inc` | `Cpu0InstrInfo.td` | `Cpu0InstrInfo.*`, `Cpu0MCTargetDesc.*` | 命令の列挙値 `Cpu0::ADDiu`、オペランド数などの属性 |
| `Cpu0GenCallingConv.inc` | `Cpu0CallingConv.td` | `Cpu0ISelLowering.cpp` | 引数の割り当て関数 `CC_Cpu0()` |
| `Cpu0GenDAGISel.inc` | 命令の `Pattern` と `Pat<>` | `Cpu0ISelDAGToDAG.cpp` | 命令選択のパターンマッチ表 |
| `Cpu0GenSDNodeInfo.inc` | `SDNode<"Cpu0ISD::...">` | `Cpu0SelectionDAGInfo.*` | Cpu0 固有ノードの列挙値 `Cpu0ISD::CALL` |
| `Cpu0GenMCCodeEmitter.inc` | 命令の `Inst` フィールド | `Cpu0MCCodeEmitter.cpp` | 命令 → 機械語 |
| `Cpu0GenDisassemblerTables.inc` | 命令の `Inst` フィールド | `Cpu0Disassembler.cpp` | 機械語 → 命令 |
| `Cpu0GenAsmWriter.inc` | 命令の `AsmString` | `Cpu0InstPrinter.cpp` | 命令 → アセンブリ文字列 |
| `Cpu0GenAsmMatcher.inc` | 命令の `AsmString` | `Cpu0AsmParser.cpp` | アセンブリ文字列 → 命令 |
| `Cpu0GenSubtargetInfo.inc` | `ProcessorModel` | `Cpu0Subtarget.*` | CPU 名と機能の一覧 |

**1 つの命令定義から、エンコーダ・デコーダ・アセンブリの出力と解析・命令選択の全てが生成される**のが TableGen の要点です。

生成されたファイルは `build/llvm/lib/Target/Cpu0/` にあります。中身を見ると理解が進みます。

## ルート: `Cpu0.td`

```tablegen
include "llvm/Target/Target.td"

include "Cpu0RegisterInfo.td"
include "Cpu0CallingConv.td"
include "Cpu0InstrInfo.td"

def Cpu0InstrInfo : InstrInfo;

def : ProcessorModel<"generic", NoSchedModel, []>;
def : ProcessorModel<"cpu032II", NoSchedModel, []>;

def Cpu0 : Target {
  let InstructionSet = Cpu0InstrInfo;
  let AssemblyParsers = [Cpu0AsmParser];
  let AssemblyWriters = [Cpu0InstPrinter];
}
```

TableGen の基本は「クラス（`class`）を定義し、そのインスタンス（`def`）を作る」ことです。`llvm/Target/Target.td` が `Register`、`Instruction`、`Target` などの基底クラスを定義しており、ターゲットはそれを継承した `def` を並べます。

## レジスタ: `Cpu0RegisterInfo.td`

```tablegen
class Cpu0Reg<bits<16> Enc, string n> : Register<n> {
  let HWEncoding = Enc;       // 命令にエンコードされる番号
  let Namespace = "Cpu0";     // C++ では Cpu0::SP のようになる
}

def ZERO : Cpu0Reg<0,  "zero">, DwarfRegNum<[0]>;
def AT   : Cpu0Reg<1,  "at">,   DwarfRegNum<[1]>;
...                                             // V0 〜 FP も同様
def SP   : Cpu0Reg<13, "sp">,   DwarfRegNum<[13]>;
def LR   : Cpu0Reg<14, "lr">,   DwarfRegNum<[14]>;
def SW   : Cpu0Reg<15, "sw">,   DwarfRegNum<[15]>;

// mult/div の結果が入るレジスタ
def HI   : Cpu0Reg<0, "hi">, DwarfRegNum<[18]>;
def LO   : Cpu0Reg<0, "lo">, DwarfRegNum<[19]>;
```

汎用レジスタは `ZERO` から `SW` までの 16 個です（抜粋では途中を省略しています）。`HI`／`LO` は命令のレジスタ欄にエンコードされないので、`Enc` は使われません。

- `def` の名前（`SP`）が C++ の列挙値 `Cpu0::SP` になります。
- 文字列（`"sp"`）がアセンブリでの名前です。
- `DwarfRegNum` はデバッグ情報でのレジスタ番号です。

### レジスタクラス

```tablegen
def CPURegs : RegisterClass<"Cpu0", [i32], 32, (add
  V0, V1, A0, A1, T9, T0, T1,
  S0, S1, FP,
  ZERO, AT, GP, SP, LR, SW)>;
```

レジスタクラスは「命令のオペランドに使えるレジスタの集合」です。引数は順に、名前空間、保持できる値の型、アラインメント、所属するレジスタです。

**並び順がそのままレジスタ割り付けの優先順**になります。退避の要らない caller-saved（`v0`〜`t1`）を先に、callee-saved（`s0`, `s1`, `fp`）を後に置いています。`zero` や `sp` もクラスには含めます（命令のオペランドとしては使えるため）が、割り付け対象からは `Cpu0RegisterInfo::getReservedRegs()` で外します。

```tablegen
def HILO : RegisterClass<"Cpu0", [i32], 32, (add HI, LO)> {
  let isAllocatable = 0;
}
```

`HI`／`LO` は `mult` や `div` が暗黙に書き込むだけなので、割り付け対象外にします。

## 呼出規約: `Cpu0CallingConv.td`

```tablegen
def CC_Cpu0 : CallingConv<[
  // i1/i8/i16 は i32 に拡張してから渡す
  CCIfType<[i1, i8, i16], CCPromoteToType<i32>>,

  // Swift の特別な引数は専用レジスタで渡す
  CCIfSwiftSelf<CCIfType<[i32], CCAssignToReg<[S0]>>>,
  CCIfSwiftError<CCIfType<[i32], CCAssignToReg<[S1]>>>,

  // 可変長引数の関数は全引数をスタックに積む
  CCIfVarArg<CCDelegateTo<CC_Cpu0_Stack>>,

  // 先頭 2 つは a0, a1
  CCIfType<[i32], CCAssignToReg<[A0, A1]>>,

  // 残りはスタック
  CCDelegateTo<CC_Cpu0_Stack>
]>;
```

規則は**上から順に**試され、最初に成功したものが採用されます。`CCAssignToReg<[A0, A1]>` は「まだ使っていないレジスタがあれば割り当てて成功、無ければ失敗して次の規則へ」という動きをします。

これが `Cpu0GenCallingConv.inc` の中で、次のような C++ 関数になります（抜粋・整形済み）。

```cpp
static bool CC_Cpu0(unsigned ValNo, MVT ValVT, MVT LocVT,
                    CCValAssign::LocInfo LocInfo, ISD::ArgFlagsTy ArgFlags,
                    Type *OrigTy, CCState &State) {
  if (LocVT == MVT::i1 || LocVT == MVT::i8 || LocVT == MVT::i16) {
    LocVT = MVT::i32;
    ...
  }
  if (ArgFlags.isSwiftSelf()) { ... }
  ...
  if (LocVT == MVT::i32) {
    static const MCPhysReg RegList1[] = { Cpu0::A0, Cpu0::A1 };
    if (MCRegister Reg = State.AllocateReg(RegList1)) {
      State.addLoc(CCValAssign::getReg(ValNo, ValVT, Reg, LocVT, LocInfo));
      return false;
    }
  }
  ...
}
```

呼出規約の詳細は [07. 呼出規約とスタックフレーム](07-calling-convention-frame.md) で扱います。

```tablegen
def CSR : CalleeSavedRegs<(add LR, FP, S1, S0)>;
```

callee-saved レジスタの一覧です。ここから `CSR_SaveList`（配列）と `CSR_RegMask`（ビットマスク）が生成され、`Cpu0RegisterInfo.cpp` が使います。

## 命令: `Cpu0InstrFormats.td` と `Cpu0InstrInfo.td`

### 命令形式

まず 3 つの命令形式をクラスにします。

```tablegen
class Cpu0Inst<dag outs, dag ins, string asmstr, list<dag> pattern>
    : Instruction {
  field bits<32> Inst;          // 32 ビットのエンコーディング
  let Namespace = "Cpu0";
  let Size = 4;

  bits<8> Opcode = 0;
  let Inst{31-24} = Opcode;

  let OutOperandList = outs;    // 出力オペランド (書き込むレジスタ)
  let InOperandList = ins;      // 入力オペランド
  let AsmString = asmstr;       // アセンブリの書式
  let Pattern = pattern;        // 命令選択パターン
}

// エンコーディングを持たない擬似命令 (後述)
class Cpu0Pseudo<dag outs, dag ins, list<dag> pattern>
    : Cpu0Inst<outs, ins, "", pattern> {
  let isCodeGenOnly = 1;        // アセンブラ／逆アセンブラの対象にしない
  let isPseudo = 1;             // エンコーダを生成しない
}

// A 型: レジスタ 3 つ + 12 ビット即値
class FA<bits<8> op, dag outs, dag ins, string asmstr, list<dag> pattern>
    : Cpu0Inst<outs, ins, asmstr, pattern> {
  bits<4>  ra;
  bits<4>  rb;
  bits<4>  rc;
  bits<12> shamt;

  let Opcode = op;
  let Inst{23-20} = ra;
  let Inst{19-16} = rb;
  let Inst{15-12} = rc;
  let Inst{11-0}  = shamt;
}
```

`Inst{23-20} = ra` は「ビット 23〜20 に `ra` という名前のオペランドの値を入れる」という意味です。**フィールド名（`ra`）とオペランド名（`$ra`）が一致**することで、エンコーダとデコーダが自動生成されます。

### 1 つの命令を読む

`addu` を例に、命令定義を分解してみます。

```tablegen
class ArithLogicR<bits<8> op, string instr_asm, SDPatternOperator OpNode,
                  bit isComm = 0>
    : FA<op, (outs CPURegs:$ra), (ins CPURegs:$rb, CPURegs:$rc),
         !strconcat(instr_asm, "\t$ra, $rb, $rc"),
         [(set CPURegs:$ra, (OpNode CPURegs:$rb, CPURegs:$rc))]> {
  let shamt = 0;
  let isCommutable = isComm;
}

def ADDu : ArithLogicR<0x11, "addu", add, 1>;
```

| 部分 | 意味 | 使われる先 |
|---|---|---|
| `0x11` | オペコード | エンコーダ／デコーダ |
| `(outs CPURegs:$ra)` | 出力は汎用レジスタ 1 つ | 全て |
| `(ins CPURegs:$rb, CPURegs:$rc)` | 入力は汎用レジスタ 2 つ | 全て |
| `"addu\t$ra, $rb, $rc"` | アセンブリの書式 | InstPrinter／AsmParser |
| `[(set $ra, (add $rb, $rc))]` | 「`add` ノードはこの命令にできる」 | 命令選択 |
| `let shamt = 0` | 使わないフィールドは 0 固定 | エンコーダ／デコーダ |
| `isCommutable` | オペランドを入れ替えてよい | 最適化 |

パターン中の `add` は、LLVM が定義しているターゲット非依存の DAG ノード（`ISD::ADD`）を指します（`llvm/include/llvm/Target/TargetSelectionDAG.td` に一覧があります）。

同じ形の命令は 1 行で定義できます。

```tablegen
def ADDu : ArithLogicR<0x11, "addu", add, 1>;
def SUBu : ArithLogicR<0x12, "subu", sub>;
def MUL  : ArithLogicR<0x17, "mul", mul, 1>;
def AND  : ArithLogicR<0x18, "and", and, 1>;
```

パターンを持たない命令（コード生成では使わず、アセンブラでだけ使う）には `null_frag` を渡します。

```tablegen
def ADD  : ArithLogicR<0x13, "add", null_frag, 1>;
```

### オペランドの種類

レジスタ以外のオペランドは `Operand` として定義します。

```tablegen
// 符号付き 16 ビット即値
def simm16 : Operand<i32> {
  let DecoderMethod = "decodeSImmOperand<16>";
}

// beq/bne の分岐先
def brtarget16 : Operand<OtherVT> {
  let EncoderMethod = "getBranch16TargetOpValue";
  let DecoderMethod = "decodeBranch16Target";
  let OperandType = "OPERAND_PCREL";
}

// メモリオペランド "offset($base)"
def mem : Operand<iPTR> {
  let PrintMethod = "printMemOperand";
  let MIOperandInfo = (ops CPURegs, simm16);
  let EncoderMethod = "getMemEncoding";
  let DecoderMethod = "decodeMem";
  let ParserMatchClass = Cpu0MemAsmOperand;
}
```

`EncoderMethod` などに書いた名前は、**手書きの C++ 関数の名前**です。生成されたコードが、そのオペランドを処理するときにこの関数を呼びます。

| 指定 | 呼ばれる関数がある場所 |
|---|---|
| `EncoderMethod` | `Cpu0MCCodeEmitter.cpp` |
| `DecoderMethod` | `Cpu0Disassembler.cpp` |
| `PrintMethod` | `Cpu0InstPrinter.cpp` |
| `ParserMatchClass` の `ParserMethod` | `Cpu0AsmParser.cpp` |

`mem` の `MIOperandInfo = (ops CPURegs, simm16)` は「アセンブリ上は 1 つのオペランドだが、内部ではベースレジスタとオフセットの 2 つ」という意味です。

### 即値の条件: `PatLeaf`

`addiu` は即値が 16 ビットに収まるときしか使えません。この条件は `PatLeaf` で書きます。

```tablegen
def immSExt16 : PatLeaf<(imm), [{ return isInt<16>(N->getSExtValue()); }]>;

def ADDiu : ArithLogicI<0x09, "addiu", add, simm16, immSExt16>;
```

`[{ ... }]` の中は C++ のコード片で、生成される命令選択コードにそのまま埋め込まれます。`N` はマッチ対象の定数ノードです。

### 命令に書き切れないパターン: `Pat<>`

「この DAG はこの命令（の組み合わせ）にする」という対応を、命令定義とは別に書けます。

```tablegen
// 16 ビットに収まらない定数は lui + ori の 2 命令
def : Pat<(i32 imm:$imm), (ORi (LUi (HI16 imm:$imm)), (LO16 imm:$imm))>;

// a == b  は  (a ^ b) <u 1
def : Pat<(seteq CPURegs:$lhs, CPURegs:$rhs),
          (SLTiu (XOR CPURegs:$lhs, CPURegs:$rhs), 1)>;

// 大小比較での分岐は slt の結果を 0 と比較する
def : Pat<(brcond (i32 (setlt CPURegs:$lhs, CPURegs:$rhs)), bb:$dst),
          (BNE (SLT CPURegs:$lhs, CPURegs:$rhs), ZERO, bb:$dst)>;
```

左が入力（ターゲット非依存の DAG）、右が出力（Cpu0 の命令）です。`HI16`／`LO16` は `SDNodeXForm` で、定数を変換する C++ コード片です。

複数のパターンにマッチする場合は、より「複雑な」（多くのノードを一度に覆う）パターンが優先されます。たとえば `x == 0` は、汎用の `seteq` パターンよりも `(seteq CPURegs:$lhs, 0)` という専用パターンが先に選ばれます。

### 擬似命令

エンコーディングを持たず、コード生成の途中だけ存在する命令です。[命令形式](#命令形式)で定義した `Cpu0Pseudo` を継承して作ります。アセンブリの書式は空文字列で、`isPseudo` と `isCodeGenOnly` が立っているので、エンコーダ・デコーダ・アセンブラのどれにも現れません。

```tablegen
class HiLoPseudo<SDPatternOperator OpNode>
    : Cpu0Pseudo<(outs CPURegs:$ra), (ins CPURegs:$rb, CPURegs:$rc),
                 [(set CPURegs:$ra, (OpNode CPURegs:$rb, CPURegs:$rc))]> {
  let Defs = [HI, LO];
  let Size = 8;
}

def PseudoSDIV : HiLoPseudo<sdiv>;   // div + mflo
```

Cpu0 の除算は結果が `HI`／`LO` に入るので、「`ra = rb / rc`」という 1 命令にはなりません。そこで命令選択の時点では 3 オペランドの擬似命令にしておき、レジスタ割り付けの後で `div` + `mflo` の 2 命令に展開します（`Cpu0InstrInfo::expandPostRAPseudo()`）。こうすると、命令選択とレジスタ割り付けは `HI`／`LO` の存在をほとんど意識せずに済みます。

`Defs = [HI, LO]` は「この命令は `HI` と `LO` を暗黙に書き換える」という宣言です。

関数からの復帰も擬似命令です。

```tablegen
def Cpu0Ret : SDNode<"Cpu0ISD::RET_GLUE", SDTNone,
                     [SDNPHasChain, SDNPOptInGlue, SDNPVariadic]>;

let isReturn = 1, isTerminator = 1, isBarrier = 1, hasCtrlDep = 1 in
  def RetLR : Cpu0Pseudo<(outs), (ins), [(Cpu0Ret)]>;
```

実際の復帰命令は `ret $lr`（`RET`）ですが、`RET` はレジスタを 1 つオペランドに取り、パターンを持ちません。`LowerReturn()` が作る `Cpu0ISD::RET_GLUE` ノード（[Cpu0 固有の DAG ノード](#cpu0-固有の-dag-ノード)）を受け止めるのは、オペランドなしの `RetLR` です。これもレジスタ割り付けの後で `ret $lr` に展開します（[08 章](08-instrinfo-branches.md)）。

`RetLR` が無いと `RET_GLUE` にマッチするパターンが 1 つも無くなり、`ret void` だけの関数でも命令選択が `Cannot select` で失敗します。最小構成のバックエンドでも必要な定義です。

### 命令の属性

```tablegen
let isBranch = 1, isTerminator = 1, isBarrier = 1 in
  def JMP : FJ<0x36, (outs), (ins jmptarget24:$addr), "jmp\t$addr",
               [(br bb:$addr)]>;

let isCall = 1, hasDelaySlot = 1, Defs = [LR] in
  def JSUB : FJ<0x3b, (outs), (ins calltarget:$addr), "jsub\t$addr", []>;
```

| 属性 | 意味 |
|---|---|
| `isTerminator` | 基本ブロックの末尾にしか置けない |
| `isBranch` | 分岐命令 |
| `isBarrier` | 次の命令に制御が流れない（無条件分岐、return） |
| `isCall` | 関数呼び出し |
| `isReturn` | 関数からの復帰 |
| `hasDelaySlot` | 遅延スロットを持つ。`Cpu0DelaySlotFiller` がこれを見て `nop` を挿入する（[08 章](08-instrinfo-branches.md)） |
| `Defs` / `Uses` | 暗黙に書く／読むレジスタ |

これらを間違えると、最適化パスが誤った変形をします。`llc -verify-machineinstrs` を付けると、多くの間違いを検出できます。

### Cpu0 固有の DAG ノード

LLVM が用意しているノードでは表せないものは、自分で定義します。

```tablegen
def Cpu0Call : SDNode<"Cpu0ISD::CALL", SDT_Cpu0Call,
                      [SDNPHasChain, SDNPOutGlue, SDNPOptInGlue,
                       SDNPVariadic]>;
def Cpu0Hi : SDNode<"Cpu0ISD::HI", SDTIntUnaryOp>;
def Cpu0Lo : SDNode<"Cpu0ISD::LO", SDTIntUnaryOp>;
```

`"Cpu0ISD::CALL"` という文字列から、C++ の列挙値 `Cpu0ISD::CALL` が生成されます（`-gen-sd-node-info`。以前の LLVM では C++ のヘッダに手で `enum` を書いていました）。これらのノードは `Cpu0ISelLowering.cpp` が作り、td のパターンが命令に変換します。

## 確認

TableGen の出力を直接見ることができます。

```console
$ cd swift-project/llvm-project/llvm
$ ../../../build/llvm/bin/llvm-tblgen -I include -I lib/Target/Cpu0 \
    lib/Target/Cpu0/Cpu0.td -print-records | grep -A40 '^def ADDu '
```

`-print-records` は、クラスの継承を全て展開した結果を表示します。`let` がどう効いているか分からなくなったときに便利です。

生成された命令選択の表を覗くこともできます。

```console
$ grep -n 'ADDiu' build/llvm/lib/Target/Cpu0/Cpu0GenDAGISel.inc | head
```

## 手で書くときのヒント

- TableGen のエラーメッセージは分かりにくいことが多いです。少しずつ足してビルドするのが近道です。
- 型の推論に失敗すると `Could not infer all types in pattern` というエラーになります。`(i32 ...)` で型を明示すると解決することが多いです。
- 命令を足したら `llvm-mc` でアセンブルと逆アセンブルを試し、エンコーディングが意図どおりか確認します（[05. MC 層](05-mc-layer.md)）。
- 既存の小さなバックエンド（`llvm/lib/Target/Lanai`、`MSP430`、`Sparc`）の `.td` は良い手本になります。
