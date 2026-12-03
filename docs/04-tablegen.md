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

## 書き換えたら確かめる

`.td` を書き換えたときは、LLVM 全体をビルドし直す前に `llvm-tblgen` を直接実行すると、1 秒とかからずに結果が分かります。以降の各節の「確認」では、次のシェル関数を使います（リポジトリのルートで定義してください）。

```console
$ L=swift-project/llvm-project/llvm
$ tblgen() { build/llvm/bin/llvm-tblgen -I $L/include -I $L/lib/Target/Cpu0 \
               $L/lib/Target/Cpu0/Cpu0.td "$@"; }
```

確認には 3 つの段階があります。

| 段階 | コマンド | 分かること |
|---|---|---|
| 1. 構文 | `tblgen -o /dev/null` | 構文エラー、未定義の名前、`let` の対象の間違い |
| 2. 生成 | `tblgen -gen-dag-isel -o /dev/null` など | そのバックエンド（生成器）が検出する意味的な誤り |
| 3. 動作 | `scripts/build-llvm.sh llc llvm-mc` の後に `llc`／`llvm-mc` | 生成されたコードが C++ と噛み合い、意図どおり動くか |

段階 1 はオプションなし（`-print-records` と同じ）で、**クラスを展開できるかどうかしか見ません**。たとえば「オペランドの数が合わないパターン」は段階 1 を通ってしまい、`-gen-dag-isel` で初めてエラーになります。`-gen-...` のオプションは、冒頭の表の生成物と 1 対 1 に対応しています（`CMakeLists.txt` の `tablegen(...)` の行と同じものです）。

全ての生成器をまとめて通すには、`.inc` だけをビルドします。

```console
$ scripts/build-llvm.sh Cpu0CommonTableGen
```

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

**確認**: まず全体が構文として通ることを確かめます。何も表示されなければ成功です。`ProcessorModel` を足したときは、CPU 名の表に入ったことも見ておきます。

```console
$ tblgen -o /dev/null
$ tblgen -gen-subtarget | grep -n '"generic"\|"cpu032II"'
```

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

**確認**: 定義したレジスタの一覧（C++ の列挙値になる名前）を表示します。

```console
$ tblgen -print-enums -class=Cpu0Reg
A0, A1, AT, EPC, FP, GP, HI, LO, LR, PC, S0, S1, SP, SW, T0, T1, T9, V0, V1, ZERO,
```

アセンブリでの名前は、ビルドした後に `llvm-mc` でその名前を使った命令をアセンブルしてみるのが確実です（[命令形式](#命令形式)の確認を参照）。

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

**確認**: 生成された配列の並びが、割り付けの優先順として意図したとおりかを見ます。

```console
$ tblgen -gen-register-info | grep -A2 'MCPhysReg CPURegs\[\]'
  const MCPhysReg CPURegs[] = {
    Cpu0::V0, Cpu0::V1, Cpu0::A0, Cpu0::A1, Cpu0::T9, Cpu0::T0, Cpu0::T1, Cpu0::S0, Cpu0::S1, Cpu0::FP, Cpu0::ZERO, Cpu0::AT, Cpu0::GP, Cpu0::SP, Cpu0::LR, Cpu0::SW,
  };
```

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

**確認**: 生成された関数を読んで、規則の順番が意図どおりかを確かめます。`CSR` は `-gen-register-info` の側に出力されます。

```console
$ tblgen -gen-callingconv | sed -n '/^static bool CC_Cpu0(/,/^}/p'
$ tblgen -gen-register-info | grep CSR_SaveList
static const MCPhysReg CSR_SaveList[] = { Cpu0::LR, Cpu0::FP, Cpu0::S1, Cpu0::S0, 0 };
```

動作は、引数が 3 つの関数をコンパイルすると分かります。3 つ目がスタックから読まれていれば、規則どおりです。

```console
$ scripts/build-llvm.sh llc
$ cat t.ll
define i32 @f(i32 %a, i32 %b, i32 %c) {
  %t = add i32 %a, %b
  %r = add i32 %t, %c
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
	addu	$v0, $a0, $a1
	ld	$v1, 0($sp)
	addu	$v0, $v0, $v1
	ret	$lr
	nop
```

（出力は命令の行だけを抜粋しています。以降も同様です。）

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

**確認**: この形式を使う命令の `Inst` を表示して、ビット配置を目で確かめます（左端がビット 31）。

```console
$ tblgen -print-records | sed -n '/^def ADDu /,/^}/p' | grep 'Inst ='
  field bits<32> Inst = { 0, 0, 0, 1, 0, 0, 0, 1, ra{3}, ra{2}, ra{1}, ra{0}, rb{3}, rb{2}, rb{1}, rb{0}, rc{3}, rc{2}, rc{1}, rc{0}, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
```

フィールド名とオペランド名の食い違いは、この表示では分かりません（オペランドを `$rx` と書いても `Inst` は `ra{3}, ...` のままです）。検出するのは `-gen-emitter` で、`No operand named ra in record ...` というエラーになります。`-gen-disassembler` は検出しないので、必ずエンコーダの側を通します。

```console
$ tblgen -gen-emitter -o /dev/null
```

最後は実際にアセンブルして、機械語が [01 章](01-cpu0-isa.md)の表どおりかを確かめます（リトルエンディアンなので、バイトは下位から並びます）。

```console
$ scripts/build-llvm.sh llvm-mc
$ echo 'addu $v0, $a0, $a1' | build/llvm/bin/llvm-mc -triple=cpu0el -show-encoding
	addu	$v0, $a0, $a1                   # encoding: [0x00,0x50,0x24,0x11]
$ echo '0x00 0x50 0x24 0x11' | build/llvm/bin/llvm-mc -triple=cpu0el -disassemble
	addu	$v0, $a0, $a1
```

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

**確認**: 命令を足したり書き換えたりしたら、展開後のレコードで主要なフィールドを見ます。

```console
$ tblgen -print-records | sed -n '/^def ADDu /,/^}/p' | grep -E 'AsmString|Pattern|isCommutable'
  string AsmString = "addu	$ra, $rb, $rc";
  list<dag> Pattern = [(set CPURegs:$ra, (add CPURegs:$rb, CPURegs:$rc))];
  bit isCommutable = 1;
```

パターンが命令選択に使えるかは `-gen-dag-isel` が検査します。そのうえで、その演算を含む IR をコンパイルし、命令選択の直後の状態（`-stop-after=finalize-isel`）で目的の命令になっているかを見ます。

```console
$ tblgen -gen-dag-isel -o /dev/null
$ scripts/build-llvm.sh llc
$ cat t.ll
define i32 @f(i32 %a, i32 %b) {
  %r = add i32 %a, %b
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o -
    %2:cpuregs = ADDu %0, %1
    $v0 = COPY %2
    RetLR implicit $v0
```

パターンを消したり間違えたりすると、ここで `Cannot select` というエラーになります。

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

**確認**: `llvm-tblgen` は関数名を文字列として出力するだけなので、**名前の綴り間違いや関数の書き忘れは、ビルドして初めてコンパイルエラーとして分かります**。ビルドが通ったら、そのオペランドを使う命令をアセンブルし、逆アセンブルして元に戻ることを確かめます。エンコード・デコード・出力・解析の 4 つの関数を一度に通せます。

```console
$ scripts/build-llvm.sh llvm-mc llvm-objdump
$ printf 'ld $v0, 4($sp)\nbeq $a0, $a1, 8\n' \
    | build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj \
    | build/llvm/bin/llvm-objdump -d -
       0: 04 00 2d 01  	ld	$v0, 4($sp)
       4: 08 00 45 37  	beq	$a0, $a1, 8 <.text+0x10>
```

### 即値の条件: `PatLeaf`

`addiu` は即値が 16 ビットに収まるときしか使えません。この条件は `PatLeaf` で書きます。

```tablegen
def immSExt16 : PatLeaf<(imm), [{ return isInt<16>(N->getSExtValue()); }]>;

def ADDiu : ArithLogicI<0x09, "addiu", add, simm16, immSExt16>;
```

`[{ ... }]` の中は C++ のコード片で、生成される命令選択コードにそのまま埋め込まれます。`N` はマッチ対象の定数ノードです。

**確認**: コード片は `Cpu0GenDAGISel.inc` にそのまま写されるので、C++ としての誤りはビルドするまで分かりません。写された結果は次のように見られます。

```console
$ tblgen -gen-dag-isel | grep -n 'isInt<16>'
$ scripts/build-llvm.sh llc
```

条件が効いているかは、境界の両側の定数で試します。`32767` は `addiu` 1 命令になり、`32768` は定数を別の命令で作ってから `addu` する形になります。

```console
$ cat t.ll
define i32 @f(i32 %a) {
  %r = add i32 %a, 32767
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
	addiu	$v0, $a0, 32767
	ret	$lr
	nop
$ sed -i '' 's/32767/32768/' t.ll      # GNU sed では -i のみ
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
	ori	$v0, $zero, 32768
	addu	$v0, $a0, $v0
	ret	$lr
	nop
```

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

**確認**: `Pat<>` の誤り（型が推論できない、出力側の命令のオペランド数が合わない、など）は `-gen-dag-isel` が検出します。**構文チェックだけでは見つからない**ので、パターンを書いたら必ずこれを通します。

```console
$ tblgen -gen-dag-isel -o /dev/null
```

通ったら、そのパターンが実際に選ばれるかを確かめます。次の例では、定数のパターンと `seteq` のパターンの両方が使われています。

```console
$ scripts/build-llvm.sh llc
$ cat t.ll
define i32 @f(i32 %a, i32 %b) {
  %s = add i32 %a, 100000
  %e = icmp eq i32 %s, %b
  %r = zext i1 %e to i32
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o -
    %2:cpuregs = LUi 1
    %3:cpuregs = ORi killed %2, 34464
    %4:cpuregs = ADDu %0, killed %3
    %5:cpuregs = XOR killed %4, %1
    %6:cpuregs = SLTiu killed %5, 1
```

どのパターンが選ばれたかを 1 ノードずつ追いたいときは、`llc -debug-only=isel` を使います（[06 章](06-codegen.md)）。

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

**確認**: 擬似命令の一覧は、基底クラスを指定して表示できます。

```console
$ tblgen -print-enums -class=Cpu0Pseudo
ADJCALLSTACKDOWN, ADJCALLSTACKUP, PseudoMULHS, PseudoMULHU, PseudoSDIV, PseudoSREM, PseudoUDIV, PseudoUREM, RetLR,
```

擬似命令は td と C++（展開する側）の両方が揃って初めて動くので、「命令選択の直後には擬似命令がある」ことと「最終的なアセンブリでは実命令になっている」ことの 2 点を見ます。

```console
$ scripts/build-llvm.sh llc
$ cat t.ll
define i32 @f(i32 %a, i32 %b) {
  %r = sdiv i32 %a, %b
  ret i32 %r
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -stop-after=finalize-isel t.ll -o -
    %2:cpuregs = PseudoSDIV %0, %1, implicit-def dead $hi, implicit-def dead $lo
    $v0 = COPY %2
    RetLR implicit $v0
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
	div	$a0, $a1
	mflo	$v0
	ret	$lr
	nop
```

展開を書き忘れた擬似命令は、アセンブリの出力時に `Cpu0AsmPrinter` の `assert`（`pseudo instruction reached the AsmPrinter`）で止まります。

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

これらを間違えると、最適化パスが誤った変形をします。

**確認**: `let ... in` がどの命令に効いているかは、展開後のレコードで確かめられます。

```console
$ tblgen -print-records | sed -n '/^def JSUB /,/^}/p' | grep -E 'isCall|hasDelaySlot|isBarrier|Defs'
  list<Register> Defs = [LR];
  bit isBarrier = 0;
  bit isCall = 1;
  bit hasDelaySlot = 1;
```

属性の間違いは `llvm-tblgen` では検出できません。ビルドした後、`llc -verify-machineinstrs` を付けてコンパイルすると、多くの間違い（末尾以外に置かれた terminator、定義されていないレジスタの使用など）を検出できます。バックエンドの回帰テストもこのオプション付きで実行されるので、まとめて流すのが手軽です。

```console
$ scripts/build-llvm.sh llc
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf -verify-machineinstrs t.ll -o /dev/null
$ build/llvm/bin/llvm-lit -v $L/test/CodeGen/Cpu0
```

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

**確認**: 生成される列挙値を表示します。C++ 側で使う名前（`Cpu0ISD::RET_GLUE` など）と一致していなければ、ビルドでコンパイルエラーになります。

```console
$ tblgen -gen-sd-node-info | grep -A5 'enum GenNodeType'
enum GenNodeType : unsigned {
  CALL = ISD::BUILTIN_OP_END,
  HI,
  LO,
  RET_GLUE,
};
```

## まとめて確認する

個々の節の確認が済んだら、最後に全体を通します。

```console
$ scripts/build-llvm.sh Cpu0CommonTableGen       # 全ての .inc を生成 (全生成器のエラー検査)
$ scripts/build-llvm.sh llc llvm-mc llvm-objdump # C++ と合わせてビルド
$ build/llvm/bin/llvm-lit -v $L/test/CodeGen/Cpu0 $L/test/MC/Cpu0
```

`test/MC/Cpu0` は命令のエンコーディングを、`test/CodeGen/Cpu0` は命令選択の結果を検査するテストです。命令やパターンを足したら、ここにテストも足しておくと、後の変更で壊したときにすぐ分かります。

`.td` の変更が Swift まで含めて正しく動くかは、`scripts/run-tests.sh` で確かめます（[02 章](02-build.md)）。

調べものには次の 2 つが便利です。

```console
$ tblgen -print-records | sed -n '/^def ADDu /,/^}/p'
$ grep -n 'ADDiu' build/llvm/lib/Target/Cpu0/Cpu0GenDAGISel.inc | head
```

`-print-records` は、クラスの継承を全て展開した結果を表示します。`let` がどう効いているか分からなくなったときに使います。2 つ目は、生成された命令選択の表から、ある命令を出力するパターンを探しています。

## 手で書くときのヒント

- TableGen のエラーメッセージは分かりにくいことが多いです。少しずつ足してビルドするのが近道です。
- 型の推論に失敗すると `Could not infer all types in pattern` というエラーになります。`(i32 ...)` で型を明示すると解決することが多いです。
- 命令を足したら `llvm-mc` でアセンブルと逆アセンブルを試し、エンコーディングが意図どおりか確認します（[05. MC 層](05-mc-layer.md)）。
- 既存の小さなバックエンド（`llvm/lib/Target/Lanai`、`MSP430`、`Sparc`）の `.td` は良い手本になります。
