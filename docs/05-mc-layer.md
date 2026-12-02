# 05. MC 層: アセンブリと機械語

MC（Machine Code）層は、アセンブリの文字列・機械語のバイト列・オブジェクトファイルを扱う層です。コンパイラ本体（コード生成）からは独立していて、`llvm-mc`（アセンブラ）や `llvm-objdump`（逆アセンブラ）はこの層だけで動きます。

バックエンドを書くときは、**MC 層を先に完成させる**のがおすすめです。コード生成に比べて単純で、`llvm-mc` と `llvm-objdump` を使って入出力を目で確認できるからです。

## 中心になるデータ構造: `MCInst`

MC 層での命令 1 個は `MCInst` で表されます。中身は「オペコード（`Cpu0::ADDiu` などの番号）」と「オペランドの配列」だけです。オペランド（`MCOperand`）は次のいずれかです。

| 種類 | 例 |
|---|---|
| レジスタ | `Cpu0::SP` |
| 即値 | `-16` |
| 式（`MCExpr`） | `%hi(msg)`、`.LBB0_2`、`sym + 4` |

MC 層の各部品は、`MCInst` と他の表現の間の変換器です。

```
                      Cpu0AsmParser                   Cpu0MCCodeEmitter
  アセンブリ文字列 ─────────────────►  MCInst  ─────────────────────────►  機械語
  "addiu $sp,$sp,-16" ◄─────────────             ◄─────────────────────  f0 ff dd 09
                      Cpu0InstPrinter                 Cpu0Disassembler
```

機械語とオブジェクトファイルの間には、さらに 2 つの部品が入ります。

```
  機械語 + Fixup  ──►  Cpu0AsmBackend  ──►  Cpu0ELFObjectWriter  ──►  .o ファイル
                        (値を埋める)          (再配置に変換)
```

## ファイル構成

```
llvm/lib/Target/Cpu0/
├── MCTargetDesc/
│   ├── Cpu0MCTargetDesc.{h,cpp}    部品の登録
│   ├── Cpu0MCAsmInfo.{h,cpp}       アセンブリの方言
│   ├── Cpu0InstPrinter.{h,cpp}     MCInst → 文字列
│   ├── Cpu0MCCodeEmitter.cpp       MCInst → 機械語
│   ├── Cpu0FixupKinds.h            Fixup の種類
│   ├── Cpu0AsmBackend.cpp          Fixup の適用
│   ├── Cpu0ELFObjectWriter.cpp     Fixup → ELF 再配置
│   └── Cpu0BaseInfo.h              オペランドのフラグ定義
├── AsmParser/
│   └── Cpu0AsmParser.cpp           文字列 → MCInst
└── Disassembler/
    └── Cpu0Disassembler.cpp        機械語 → MCInst
```

## 部品の登録: `Cpu0MCTargetDesc.cpp`

```cpp
extern "C" void LLVMInitializeCpu0TargetMC() {
  Target &T = getTheCpu0Target();
  RegisterMCAsmInfo<Cpu0MCAsmInfo> X(T);
  TargetRegistry::RegisterMCInstrInfo(T, createCpu0MCInstrInfo);
  TargetRegistry::RegisterMCRegInfo(T, createCpu0MCRegisterInfo);
  TargetRegistry::RegisterMCSubtargetInfo(T, createCpu0MCSubtargetInfo);
  TargetRegistry::RegisterMCCodeEmitter(T, createCpu0MCCodeEmitter);
  TargetRegistry::RegisterMCAsmBackend(T, createCpu0AsmBackend);
  TargetRegistry::RegisterMCInstPrinter(T, createCpu0MCInstPrinter);
  TargetRegistry::RegisterELFStreamer(T, createMCStreamer);
  TargetRegistry::RegisterMCInstrAnalysis(T, createCpu0InstrAnalysis);
}
```

[03 章](03-registering-target.md)で作った「名札」（`Target`）に、MC 層の各部品を作る関数を登録します。このファイルは TableGen が生成した表を実体化する場所でもあります。

```cpp
#define GET_INSTRINFO_MC_DESC
#include "Cpu0GenInstrInfo.inc"      // 命令の表

#define GET_REGINFO_MC_DESC
#include "Cpu0GenRegisterInfo.inc"   // レジスタの表
```

`.inc` ファイルは、`#define` するマクロによって取り出す部分が変わります。`GET_REGINFO_ENUM` なら列挙値だけ、`GET_REGINFO_MC_DESC` なら表の実体、という具合です。列挙値は `Cpu0MCTargetDesc.h` で取り込んでいるので、このヘッダを `#include` すれば `Cpu0::SP` や `Cpu0::ADDiu` が使えます。

## アセンブリの方言: `Cpu0MCAsmInfo.cpp`

```cpp
Cpu0MCAsmInfo::Cpu0MCAsmInfo(const Triple &TheTriple,
                             const MCTargetOptions &Options) {
  IsLittleEndian = true;
  CommentString = "#";
  PrivateGlobalPrefix = ".L";
  MinInstAlignment = 4;
  SupportsDebugInformation = true;
  ExceptionsType = ExceptionHandling::None;
}
```

コメント文字やローカルラベルの接頭辞など、アセンブリの書式に関する設定です。`ExceptionsType = None` にしているので、例外処理用の `.eh_frame` セクションは出力されません。

`%hi(sym)`／`%lo(sym)` の出力もここで行います。

```cpp
void Cpu0MCAsmInfo::printSpecifierExpr(raw_ostream &OS,
                                       const MCSpecifierExpr &Expr) const {
  switch (Expr.getSpecifier()) {
  case Cpu0::S_ABS_HI: OS << "%hi("; break;
  case Cpu0::S_ABS_LO: OS << "%lo("; break;
  ...
  }
  printExpr(OS, *Expr.getSubExpr());
  OS << ')';
}
```

`MCSpecifierExpr` は「式 + ターゲット固有の種別」を表す `MCExpr` です（以前の LLVM では、ターゲットごとに `Cpu0MCExpr` のようなクラスを作っていました）。

## MCInst → 文字列: `Cpu0InstPrinter.cpp`

命令全体の出力は、TableGen が命令の `AsmString` から生成した `printInstruction()` が行います。手書きするのはオペランド 1 個の表示だけです。

```cpp
void Cpu0InstPrinter::printOperand(const MCInst *MI, unsigned OpNo,
                                   raw_ostream &O) {
  const MCOperand &Op = MI->getOperand(OpNo);
  if (Op.isReg()) {
    printRegName(O, Op.getReg());     // "$sp"
    return;
  }
  if (Op.isImm()) {
    O << Op.getImm();
    return;
  }
  MAI.printExpr(O, *Op.getExpr());    // "%hi(msg)" など
}

// td で PrintMethod = "printMemOperand" と指定したオペランド用
void Cpu0InstPrinter::printMemOperand(const MCInst *MI, unsigned OpNo,
                                      raw_ostream &O) {
  printOperand(MI, OpNo + 1, O);      // オフセット
  O << '(';
  printOperand(MI, OpNo, O);          // ベースレジスタ
  O << ')';
}
```

## MCInst → 機械語: `Cpu0MCCodeEmitter.cpp`

ビットの並べ方は、TableGen が命令の `Inst` フィールドから生成した `getBinaryCodeForInstr()` が知っています。

```cpp
void Cpu0MCCodeEmitter::encodeInstruction(const MCInst &Inst,
                                          SmallVectorImpl<char> &CB,
                                          SmallVectorImpl<MCFixup> &Fixups,
                                          const MCSubtargetInfo &STI) const {
  uint32_t Bits = getBinaryCodeForInstr(Inst, Fixups, STI);
  // 32 ビットの命令ワードをリトルエンディアンで書き出す
  support::endian::write<uint32_t>(CB, Bits, llvm::endianness::little);
}
```

生成コードは、オペランドの値を得るために手書きの関数を呼びます。既定は `getMachineOpValue()` で、td の `EncoderMethod` で別の関数を指定することもできます。

```cpp
unsigned Cpu0MCCodeEmitter::getMachineOpValue(const MCInst &Inst,
                                              const MCOperand &MO,
                                              SmallVectorImpl<MCFixup> &Fixups,
                                              const MCSubtargetInfo &STI) const {
  if (MO.isReg())
    return Ctx.getRegisterInfo()->getEncodingValue(MO.getReg());
  if (MO.isImm())
    return static_cast<unsigned>(MO.getImm());

  // シンボルを含む式。値はまだ分からないので 0 を入れておき、
  // 「ここを後で埋めてほしい」という Fixup を記録する。
  const MCExpr *Expr = MO.getExpr();
  ...
  case Cpu0::S_ABS_HI:
    Fixups.push_back(MCFixup::create(0, Expr, Cpu0::fixup_Cpu0_HI16));
  ...
  return 0;
}
```

## Fixup と再配置

**Fixup** は MC 層の重要な概念です。命令をエンコードする時点では、ラベルやシンボルのアドレスは決まっていません。そこで「値は 0 にしておくので、後でここを埋めてほしい」というメモを残します。これが Fixup です。

Fixup のその後は 2 通りです。

1. **アセンブラが解決できる場合**: 同じセクション内のラベルへの分岐など。全ての命令の配置が決まった後、`Cpu0AsmBackend::applyFixup()` が命令のビットに値を書き込みます。
2. **アセンブラでは解決できない場合**: 他のファイルの関数の呼び出しや、絶対アドレスなど。`Cpu0ELFObjectWriter` が ELF の再配置に変換して `.o` に記録し、リンカに任せます。

Cpu0 の Fixup は 4 種類です（`Cpu0FixupKinds.h`）。

| Fixup | 使う命令 | 対応する再配置 |
|---|---|---|
| `fixup_Cpu0_HI16` | `lui r, %hi(sym)` | `R_CPU0_HI16` |
| `fixup_Cpu0_LO16` | `ori r, r, %lo(sym)` など | `R_CPU0_LO16` |
| `fixup_Cpu0_PC16` | `beq`, `bne` | `R_CPU0_PC16` |
| `fixup_Cpu0_PC24` | `jmp`, `jsub` | `R_CPU0_PC24` |

データ（`.long sym`）には、LLVM 共通の `FK_Data_4` が使われます。

### Fixup の適用: `Cpu0AsmBackend.cpp`

```cpp
void Cpu0AsmBackend::applyFixup(const MCFragment &F, const MCFixup &Fixup,
                                const MCValue &Target,
                                MutableArrayRef<char> Data, uint64_t Value,
                                bool IsResolved) {
  // アセンブラでは値が決まらない: 再配置として記録してリンカに任せる
  if (!IsResolved) {
    Asm->getWriter().recordRelocation(F, Fixup, Target, Value);
    return;
  }

  switch (Kind) {
  ...
  case Cpu0::fixup_Cpu0_PC16:
    // Value は「Fixup のある命令のアドレス」からの距離。
    // CPU は「次の命令 (PC+4)」を基準に分岐するので 4 を引く。
    SValue -= 4;
    if (!isInt<16>(SValue))
      Ctx.reportError(Fixup.getLoc(), "branch target out of range (16 bits)");
    Value = SValue & 0xffff;
    NumBytes = 4;
    break;
  ...
  }

  // リトルエンディアンなので、下位バイトから順に OR していけばよい
  for (unsigned I = 0; I != NumBytes; ++I)
    Data[Offset + I] |= uint8_t(Value >> (I * 8));
}
```

「PC 相対の基準は次の命令」という Cpu0 の仕様が、`-4` として現れています。同じ補正はリンカ（`lld/ELF/Arch/Cpu0.cpp`）にも、シミュレータ（`pc + 4 + offset`）にもあります。**この 3 か所の約束が揃っていないと、分岐が 4 バイトずれます。**

### Fixup → 再配置: `Cpu0ELFObjectWriter.cpp`

```cpp
unsigned Cpu0ELFObjectWriter::getRelocType(const MCFixup &Fixup,
                                           const MCValue &Target,
                                           bool IsPCRel) const {
  switch (Fixup.getKind()) {
  case FK_Data_4:
    return IsPCRel ? ELF::R_CPU0_PC32 : ELF::R_CPU0_32;
  case Cpu0::fixup_Cpu0_HI16:
    return ELF::R_CPU0_HI16;
  ...
  }
}
```

コンストラクタで `HasRelocationAddend = true` を指定しているので、再配置は加数付き（RELA）になります。加数が再配置エントリ側に入るので、命令のビットは 0 のままで構いません。

## 文字列 → MCInst: `Cpu0AsmParser.cpp`

アセンブリの解析は 2 段階です。

1. **手書き**: 1 行を「オペランドの列」に分解する（`parseInstruction()`）
2. **TableGen 生成**: オペランドの列がどの命令に当てはまるかを決め、`MCInst` を作る（`MatchInstructionImpl()`）

オペランドは `Cpu0Operand` で表します。種類は 4 つです。

```cpp
struct Cpu0Operand : public MCParsedAsmOperand {
  enum KindTy {
    Token,     // ニーモニックなどの文字列
    Register,  // $sp
    Immediate, // 123, sym, %hi(sym)
    Memory,    // 8($sp)
  } Kind;
  ...
};
```

`addiu $sp, $sp, -16` は `[Token "addiu", Register SP, Register SP, Immediate -16]` になります。生成されたマッチャは、これを命令表と照合して `Cpu0::ADDiu` を見つけ、`addRegOperands()` や `addImmOperands()` を呼んで `MCInst` を組み立てます。

メモリオペランド `8($sp)` だけは、文法が特殊なので専用の解析関数を使います。td で次のように指定しておくと、ロード／ストア命令のその位置で `parseMemOperand()` が呼ばれます。

```tablegen
def Cpu0MemAsmOperand : AsmOperandClass {
  let Name = "Mem";
  let RenderMethod = "addMemOperands";
  let ParserMethod = "parseMemOperand";
}
```

字句解析は LLVM 共通の `AsmLexer` が行います。`$sp` は「`$`」と「識別子 `sp`」の 2 トークンになるので、`$` を見たら次のトークンをレジスタ名として読みます。

## 機械語 → MCInst: `Cpu0Disassembler.cpp`

```cpp
DecodeStatus Cpu0Disassembler::getInstruction(MCInst &Instr, uint64_t &Size,
                                              ArrayRef<uint8_t> Bytes,
                                              uint64_t Address,
                                              raw_ostream &CStream) const {
  if (Bytes.size() < 4) { ... }
  uint32_t Insn = support::endian::read32le(Bytes.data());
  Size = 4;
  return decodeInstruction(DecoderTableCpu032, Instr, Insn, Address, this,
                           STI);
}
```

`DecoderTableCpu032` は TableGen が生成する判定表です（`Cpu0` は td の `DecoderNamespace`、`32` は命令のビット数）。手書きするのは、ビット列からオペランドを復元する関数です。

```cpp
// 4 ビットのレジスタ番号 -> Cpu0::xx
static DecodeStatus DecodeCPURegsRegisterClass(MCInst &Inst, unsigned RegNo,
                                               uint64_t Address,
                                               const MCDisassembler *Decoder) {
  static const MCPhysReg GPRByNumber[16] = { Cpu0::ZERO, Cpu0::AT, ... };
  Inst.addOperand(MCOperand::createReg(GPRByNumber[RegNo]));
  return MCDisassembler::Success;
}
```

`Decode<レジスタクラス名>RegisterClass` という名前は、生成コードが決め打ちで呼ぶ名前です。

### 同じ機械語を持つ命令

`ret` と `jr` は機械語が同じです（どちらも `pc = R[ra]`）。コード生成では「復帰」と「間接分岐」を区別したいので 2 つの命令を定義していますが、デコーダは区別できません。そこで `JR` に `isCodeGenOnly = 1` を付けてデコーダとアセンブラの対象から外し、アセンブリで `jr` と書けるように別名を定義しています。

```tablegen
let isBranch = 1, isIndirectBranch = 1, isCodeGenOnly = 1 in
  def JR : JumpReg<"jr", [(brind CPURegs:$ra)]>;

def : InstAlias<"jr $ra", (RET CPURegs:$ra), 0>;
```

## 確認

MC 層は、コード生成が無くても次のように試せます。

```console
$ cat > t.s <<'EOF'
start:
        addiu $sp, $sp, -16
        st    $lr, 12($sp)
        lui   $a0, %hi(msg)
        ori   $a0, $a0, %lo(msg)
        jsub  puts
        nop
        beq   $v0, $zero, start
        nop
EOF

# エンコーディングを表示
$ build/llvm/bin/llvm-mc -triple=cpu0el -show-encoding t.s
start:
	addiu	$sp, $sp, -16                   # encoding: [0xf0,0xff,0xdd,0x09]
	st	$lr, 12($sp)                    # encoding: [0x0c,0x00,0xed,0x02]
	lui	$a0, %hi(msg)                   # encoding: [A,A,0x40,0x0f]
                                        #   fixup A - offset: 0, value: %hi(msg), kind: fixup_Cpu0_HI16
	ori	$a0, $a0, %lo(msg)              # encoding: [A,A,0x44,0x0d]
                                        #   fixup A - offset: 0, value: %lo(msg), kind: fixup_Cpu0_LO16
	jsub	puts                            # encoding: [A,A,A,0x3b]
                                        #   fixup A - offset: 0, value: puts, kind: fixup_Cpu0_PC24
	nop                                     # encoding: [0x00,0x00,0x00,0x00]
	beq	$v0, $zero, start               # encoding: [A,A,0x20,0x37]
                                        #   fixup A - offset: 0, value: start, kind: fixup_Cpu0_PC16
	nop                                     # encoding: [0x00,0x00,0x00,0x00]

# オブジェクトファイルにして逆アセンブル (-r で再配置も表示)
$ build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj t.s -o t.o
$ build/llvm/bin/llvm-objdump -d -r t.o
00000000 <start>:
       0: f0 ff dd 09  	addiu	$sp, $sp, -16
       4: 0c 00 ed 02  	st	$lr, 12($sp)
       8: 00 00 40 0f  	lui	$a0, 0
			00000008:  R_CPU0_HI16	msg
       c: 00 00 44 0d  	ori	$a0, $a0, 0
			0000000c:  R_CPU0_LO16	msg
      10: 00 00 00 3b  	jsub	0 <start+0x14>
			00000010:  R_CPU0_PC24	puts
      14: 00 00 00 00  	nop
      18: e4 ff 20 37  	beq	$v0, $zero, -28 <start>
      1c: 00 00 00 00  	nop
```

バイト列はリトルエンディアンなので、右から読むと命令ワードになります。`f0 ff dd 09` は `0x09ddfff0` です。

確認するポイント:

- `addiu $sp, $sp, -16` が `0x09ddfff0`（op=0x09, ra=13, rb=13, cx=0xfff0）になっているか
- `beq ... start` は同じセクション内なので、再配置が付かずオフセットが埋まっているか（`0x18` 番地の `beq` から `start` へは、次の命令 `0x1c` を基準に -28）
- `jsub puts` に `R_CPU0_PC24`、`lui`／`ori` に `R_CPU0_HI16`／`R_CPU0_LO16` が付いているか
- 逆アセンブル結果が元のアセンブリと一致するか

`llc` の出力をアセンブルし直して同じバイト列になるかを見るのも良いテストです。

```console
$ llc -mtriple=cpu0el-none-none-elf a.ll -o a.s
$ llc -mtriple=cpu0el-none-none-elf a.ll -filetype=obj -o a.o
$ llvm-mc -triple=cpu0el -filetype=obj a.s -o a2.o
$ cmp a.o a2.o
```

回帰テストは `llvm/test/MC/Cpu0/` にあります。

```console
$ build/llvm/bin/llvm-lit -v swift-project/llvm-project/llvm/test/MC/Cpu0
```

## 手で書くときのヒント

- 書く順番は、`MCAsmInfo` → `InstPrinter` → `MCCodeEmitter` → `AsmBackend`／`ELFObjectWriter` → `Disassembler` → `AsmParser` がおすすめです。前の 4 つがあれば `llc` で `.s` と `.o` を出力でき、後の 2 つは `llvm-objdump` と `llvm-mc` のためのものです。
- 生成コードが呼ぶ関数（`getMachineOpValue`、`DecodeCPURegsRegisterClass`、`printOperand` など）は、名前と引数が決まっています。足りないとコンパイルエラーになるので、エラーメッセージを見て足していけば揃います。
- `llvm-mc -show-encoding` と `llvm-objdump -d` を往復させるテストは、エンコーダとデコーダの両方のバグを見つけてくれます。
