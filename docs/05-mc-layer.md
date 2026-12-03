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

**確認**: `llvm-mc` で 1 命令をアセンブルします。`llvm-mc` は起動時に、ここで登録した `MCAsmInfo`・`MCRegisterInfo`・`MCSubtargetInfo`・`MCInstrInfo` を取り出し、`-show-encoding` を付けると `MCCodeEmitter` と `MCAsmBackend` も使うので、結果が表示されれば登録は揃っています。これらの登録が漏れていると、`llvm-mc` の `assert`（`Unable to create target asm info!` など）で止まります。

```console
$ scripts/build-llvm.sh llvm-mc
$ echo 'addiu $sp, $sp, -16' | build/llvm/bin/llvm-mc -triple=cpu0el -show-encoding
	addiu	$sp, $sp, -16                   # encoding: [0xf0,0xff,0xdd,0x09]
```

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

**確認**: ここの設定は `llc` が出力するアセンブリに現れるので、次の `Cpu0InstPrinter.cpp` と合わせて確かめます。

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

**確認**: 分岐とグローバル変数の読み出しを含む関数をコンパイルし、出力されたアセンブリを見ます。

```console
$ scripts/build-llvm.sh llc llvm-readelf
$ cat t.ll
@msg = global i32 42

define i32 @f(i32 %a) {
entry:
  %c = icmp eq i32 %a, 0
  br i1 %c, label %then, label %else
then:
  %v = load i32, ptr @msg
  ret i32 %v
else:
  ret i32 %a
}
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -o -
f:                                      # @f
# %bb.0:                                # %entry
	beq	$a0, $zero, .LBB0_2
	nop
# %bb.1:                                # %else
	addu	$v0, $a0, $zero
	ret	$lr
	nop
.LBB0_2:                                # %then
	lui	$v0, %hi(msg)
	ori	$v0, $v0, %lo(msg)
	ld	$v0, 0($v0)
	ret	$lr
	nop
```

（関数 `f` の部分だけを抜粋しています。）

| 見るところ | 対応するコード |
|---|---|
| コメントが `#` で始まる、ローカルラベルが `.L` で始まる | `Cpu0MCAsmInfo` のコンストラクタ |
| `%hi(msg)`、`%lo(msg)` | `printSpecifierExpr()` |
| `$a0`、`.LBB0_2` などのオペランド | `printOperand()` |
| `0($v0)` | `printMemOperand()` |

`.eh_frame` が出力されないことは、オブジェクトファイルのセクション一覧で確かめます。

```console
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf t.ll -filetype=obj -o t.o
$ build/llvm/bin/llvm-readelf -S t.o | grep -c eh_frame
0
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

**確認**: `llvm-mc -show-encoding` で、レジスタ・即値・式の 3 種類のオペランドを通します。バイト列が [01 章](01-cpu0-isa.md)の表どおりで、下位バイトから並んでいれば、エンコードとリトルエンディアンでの書き出しは合っています。シンボルを含む式は、値が入る位置が `A` と表示され、その下に記録された Fixup が出ます。

```console
$ scripts/build-llvm.sh llvm-mc
$ printf 'addu $v0, $a0, $a1\naddiu $sp, $sp, -16\nlui $a0, %%hi(msg)\n' \
    | build/llvm/bin/llvm-mc -triple=cpu0el -show-encoding
	addu	$v0, $a0, $a1                   # encoding: [0x00,0x50,0x24,0x11]
	addiu	$sp, $sp, -16                   # encoding: [0xf0,0xff,0xdd,0x09]
	lui	$a0, %hi(msg)                   # encoding: [A,A,0x40,0x0f]
                                        #   fixup A - offset: 0, value: %hi(msg), kind: fixup_Cpu0_HI16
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

**確認**: 同じセクション内のラベルへの分岐をオブジェクトファイルにし、逆アセンブルして埋められた値を見ます。

```console
$ scripts/build-llvm.sh llvm-mc llvm-objdump llvm-readelf
$ cat t.s
start:
        beq   $v0, $zero, target
        jmp   target
        nop
target:
        bne   $v0, $v1, start
        jsub  puts
        lui   $a0, %hi(msg)
        ori   $a0, $a0, %lo(msg+4)
        .data
        .long start
$ build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj t.s -o t.o
$ build/llvm/bin/llvm-objdump -d t.o
00000000 <start>:
       0: 08 00 20 37  	beq	$v0, $zero, 8 <target>
       4: 04 00 00 36  	jmp	4 <target>
       8: 00 00 00 00  	nop

0000000c <target>:
       c: f0 ff 23 38  	bne	$v0, $v1, -16 <start>
      10: 00 00 00 3b  	jsub	0 <target+0x8>
      14: 00 00 40 0f  	lui	$a0, 0
      18: 00 00 44 0d  	ori	$a0, $a0, 0
```

（出力は逆アセンブルの部分だけを抜粋しています。）

`0x0` 番地の `beq` から `target`（`0xc`）へは、次の命令 `0x4` を基準に 8、`0xc` 番地の `bne` から `start` へは、`0x10` を基準に -16 です。命令に埋められた値（`08 00`、`f0 ff`）がこのとおりなら、`-4` の補正は合っています。`jsub puts` 以降は、アセンブラでは値が決まらないので 0 のままです（次の節で確かめます）。

範囲の検査は、届かない距離の分岐を書いて確かめます。

```console
$ printf 'beq $v0, $zero, far\n.space 0x20000\nfar:\n' \
    | build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj -o /dev/null
<stdin>:1:17: error: branch target out of range (16 bits)
beq $v0, $zero, far
                ^
```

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

**確認**: 前の節で作った `t.o` の再配置を表示します。

```console
$ build/llvm/bin/llvm-readelf -r t.o

Relocation section '.rela.text' at offset 0xb4 contains 3 entries:
 Offset     Info    Type                Sym. Value  Symbol's Name + Addend
00000010  0000040d R_CPU0_PC24            00000000   puts + 0
00000014  00000505 R_CPU0_HI16            00000000   msg + 0
00000018  00000506 R_CPU0_LO16            00000000   msg + 4

Relocation section '.rela.data' at offset 0xd8 contains 1 entries:
 Offset     Info    Type                Sym. Value  Symbol's Name + Addend
00000000  00000102 R_CPU0_32              00000000   .text + 0
```

確認するポイント:

- 命令と再配置の種類が、Fixup の表のとおりに対応しているか（`jsub` に `R_CPU0_PC24`、`%hi`／`%lo` に `R_CPU0_HI16`／`R_CPU0_LO16`、`.long` に `R_CPU0_32`）
- セクション名が `.rela.` で始まり、`%lo(msg+4)` の加数 4 が `Addend` の欄に入っているか（RELA）
- アセンブラが解決した `beq`・`jmp`・`bne`（`0x0`、`0x4`、`0xc` 番地）に再配置が付いていないか

`llvm-objdump -d -r t.o` を使うと、再配置を命令の直後に表示できます。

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

**確認**: `llvm-mc -show-inst` は、解析の結果できた `MCInst` を表示します。オペコードと、オペランドの数・種類・順番が意図どおりかを見ます。

```console
$ scripts/build-llvm.sh llvm-mc
$ printf 'addiu $sp, $sp, -16\nst $lr, 12($sp)\nlui $a0, %%hi(msg)\n' \
    | build/llvm/bin/llvm-mc -triple=cpu0el -show-inst
	addiu	$sp, $sp, -16                   # <MCInst #324 ADDiu
                                        #  <MCOperand Reg:9>
                                        #  <MCOperand Reg:9>
                                        #  <MCOperand Imm:-16>>
	st	$lr, 12($sp)                    # <MCInst #385 ST
                                        #  <MCOperand Reg:7>
                                        #  <MCOperand Reg:9>
                                        #  <MCOperand Imm:12>>
	lui	$a0, %hi(msg)                   # <MCInst #352 LUi
                                        #  <MCOperand Reg:12>
                                        #  <MCOperand Expr:specifier(1,msg)>>
```

`Reg:` の数字は列挙値（`Cpu0::SP` = 9、`Cpu0GenRegisterInfo.inc` にあります）で、命令にエンコードされる番号（13）ではありません。メモリオペランド `12($sp)` は、ベースレジスタとオフセットの 2 つのオペランドになっています。

誤った入力がエラーになることも確かめます。オペランドの種類が合わない場合は生成されたマッチャが、レジスタ名の間違いは手書きの側が検出します。

```console
$ echo 'addu $sp, $sp, 4' | build/llvm/bin/llvm-mc -triple=cpu0el
<stdin>:1:16: error: invalid operand for instruction
addu $sp, $sp, 4
               ^
$ echo 'addiu $sp, $xx, 4' | build/llvm/bin/llvm-mc -triple=cpu0el
<stdin>:1:12: error: invalid register name
addiu $sp, $xx, 4
           ^
```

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

**確認**: `llvm-mc -disassemble` にバイト列を渡します。[MCInst → 機械語](#mcinst--機械語-cpu0mccodeemittercpp)の確認で得たバイト列を入れて、元の命令に戻ることを見ます。どの命令にも当てはまらないバイト列は、警告になります。

```console
$ scripts/build-llvm.sh llvm-mc
$ echo '0x00 0x50 0x24 0x11  0xf0 0xff 0xdd 0x09' \
    | build/llvm/bin/llvm-mc -triple=cpu0el -disassemble
	addu	$v0, $a0, $a1
	addiu	$sp, $sp, -16
$ echo '0x00 0x00 0x00 0xff' | build/llvm/bin/llvm-mc -triple=cpu0el -disassemble
<stdin>:1:1: warning: invalid instruction encoding
0x00 0x00 0x00 0xff
^
```

### 同じ機械語を持つ命令

`ret` と `jr` は機械語が同じです（どちらも `pc = R[ra]`）。コード生成では「復帰」と「間接分岐」を区別したいので 2 つの命令を定義していますが、デコーダは区別できません。そこで `JR` に `isCodeGenOnly = 1` を付けてデコーダとアセンブラの対象から外し、アセンブリで `jr` と書けるように別名を定義しています。

```tablegen
let isBranch = 1, isIndirectBranch = 1, isCodeGenOnly = 1 in
  def JR : JumpReg<"jr", [(brind CPURegs:$ra)]>;

def : InstAlias<"jr $ra", (RET CPURegs:$ra), 0>;
```

**確認**: `jr` と書いたものが `RET` としてアセンブルされ、逆アセンブルでは `ret` と表示されることを見ます。

```console
$ echo 'jr $t9' | build/llvm/bin/llvm-mc -triple=cpu0el -show-encoding
	ret	$t9                             # encoding: [0x00,0x00,0x60,0x3c]
$ echo '0x00 0x00 0x60 0x3c' | build/llvm/bin/llvm-mc -triple=cpu0el -disassemble
	ret	$t9
```

同じ機械語の命令が 2 つともデコーダの対象になっていると、`llvm-tblgen` の `-gen-disassembler` が `Decoding Conflict` というエラーで、衝突している命令の名前を表示します。td を書き換えたら、ビルドの前にこれを通しておくと早く分かります（`tblgen` は [04 章](04-tablegen.md#書き換えたら確かめる)で定義したシェル関数です）。

```console
$ tblgen -gen-disassembler -o /dev/null
```

## まとめて確認する

個々の節の確認が済んだら、最後に 1 つのファイルで全体を通します。MC 層は、コード生成が無くても次のように試せます。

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
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf a.ll -o a.s
$ build/llvm/bin/llc -mtriple=cpu0el-none-none-elf a.ll -filetype=obj -o a.o
$ build/llvm/bin/llvm-mc -triple=cpu0el -filetype=obj a.s -o a2.o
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
