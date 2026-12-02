import Testing

@testable import Cpu0Core

/// 命令ワードを組み立てるヘルパ (テスト用の超簡易アセンブラ)。
enum Asm {
    static func a(_ op: Opcode, _ ra: Int, _ rb: Int, _ rc: Int, _ cx: UInt32 = 0) -> UInt32 {
        UInt32(op.rawValue) << 24 | UInt32(ra) << 20 | UInt32(rb) << 16 | UInt32(rc) << 12
            | (cx & 0xfff)
    }
    static func l(_ op: Opcode, _ ra: Int, _ rb: Int, _ imm: Int32) -> UInt32 {
        UInt32(op.rawValue) << 24 | UInt32(ra) << 20 | UInt32(rb) << 16
            | (UInt32(bitPattern: imm) & 0xffff)
    }
    static func j(_ op: Opcode, _ offset: Int32) -> UInt32 {
        UInt32(op.rawValue) << 24 | (UInt32(bitPattern: offset) & 0xff_ffff)
    }
    static let nop: UInt32 = 0
    /// ret $lr と、その遅延スロットの nop
    static let ret: [UInt32] = [a(.ret, 14, 0, 0), nop]
}

typealias R = CPU.Reg

/// プログラムを 0 番地に置いて、lr (= -1) へ ret するまで実行する。
func run(_ program: [UInt32], setup: (CPU) -> Void = { _ in }) throws
    -> (cpu: CPU, output: String)
{
    let memory = Memory(size: 0x10000)
    for (i, word) in program.enumerated() {
        try memory.write32(UInt32(i * 4), word)
    }
    let cpu = CPU(memory: memory)
    cpu.reset(entry: 0)
    cpu.setRegister(R.sp, 0x10000)
    var output: [UInt8] = []
    cpu.putchar = { output.append($0) }
    setup(cpu)
    let trap = cpu.run(maxInstructions: 10_000)
    guard case .exit = trap else {
        throw trap ?? Trap.illegalInstruction(word: 0)
    }
    return (cpu, String(decoding: output, as: UTF8.self))
}

@Test func addiuSignExtendsImmediate() throws {
    let (cpu, _) = try run([Asm.l(.addiu, R.v0, R.zero, -5)] + Asm.ret)
    #expect(cpu.r[R.v0] == 0xffff_fffb)
}

@Test func zeroRegisterIsNeverWritten() throws {
    let (cpu, _) = try run(
        [
            Asm.l(.addiu, R.zero, R.zero, 123),
            Asm.a(.addu, R.v0, R.zero, R.zero),
        ] + Asm.ret)
    #expect(cpu.r[R.zero] == 0)
    #expect(cpu.r[R.v0] == 0)
}

@Test func luiOriBuilds32BitConstant() throws {
    let (cpu, _) = try run(
        [
            Asm.l(.lui, R.v0, 0, 0x1234),
            Asm.l(.ori, R.v0, R.v0, 0x5678),
        ] + Asm.ret)
    #expect(cpu.r[R.v0] == 0x1234_5678)
}

@Test func memoryIsLittleEndian() throws {
    let (cpu, _) = try run(
        [
            Asm.l(.lui, R.a0, 0, 0x8765),
            Asm.l(.ori, R.a0, R.a0, 0x4321),
            Asm.l(.st, R.a0, R.sp, -4),
            Asm.l(.ld, R.v0, R.sp, -4),
            Asm.l(.lb, R.v1, R.sp, -4),  // 最下位アドレスの 1 バイト = 最下位バイト
            Asm.l(.lb, R.t0, R.sp, -1),  // 最上位バイト (符号拡張される)
            Asm.l(.lhu, R.t9, R.sp, -2),  // 上位アドレス側の 2 バイト = 上位 16 ビット
        ] + Asm.ret)
    #expect(cpu.r[R.v0] == 0x8765_4321)
    #expect(cpu.r[R.v1] == 0x21)
    #expect(cpu.r[R.t0] == 0xffff_ff87)
    #expect(cpu.r[R.t9] == 0x8765)
}

@Test func uninitializedMemoryReadsAsFF() throws {
    let (cpu, _) = try run([Asm.l(.ld, R.v0, R.sp, -8)] + Asm.ret)
    #expect(cpu.r[R.v0] == 0xffff_ffff)
}

@Test func sltAndBranches() throws {
    // v0 = (a0 < a1) ? 10 : 20  を分岐で実装
    let program =
        [
            Asm.a(.slt, R.v1, R.a0, R.a1),
            Asm.l(.beq, R.v1, R.zero, 16),  // 偽なら else へ (次の命令 + 16)
            Asm.nop,  // 遅延スロット
            Asm.l(.addiu, R.v0, R.zero, 10),
        ] + Asm.ret + [
            // else:
            Asm.l(.addiu, R.v0, R.zero, 20)
        ] + Asm.ret
    let less = try run(program) {
        $0.setRegister(R.a0, UInt32(bitPattern: -1))
        $0.setRegister(R.a1, 1)
    }
    #expect(less.cpu.r[R.v0] == 10)
    let greater = try run(program) {
        $0.setRegister(R.a0, 5)
        $0.setRegister(R.a1, 1)
    }
    #expect(greater.cpu.r[R.v0] == 20)
}

@Test func delaySlotIsExecutedBeforeBranching() throws {
    let (cpu, _) = try run(
        [
            Asm.l(.beq, R.zero, R.zero, 8),  // 必ず成立。target へ
            Asm.l(.addiu, R.v0, R.zero, 1),  // 遅延スロット: 分岐前に実行される
            Asm.l(.addiu, R.v0, R.v0, 100),  // 飛び越されるので実行されない
            // target:
            Asm.l(.addiu, R.v0, R.v0, 10),
        ] + Asm.ret)
    #expect(cpu.r[R.v0] == 11)
}

@Test func jmpHasNoDelaySlot() throws {
    let (cpu, _) = try run(
        [
            Asm.j(.jmp, 4),  // 1 命令飛ばす
            Asm.l(.addiu, R.v0, R.zero, 100),  // 実行されない
            Asm.l(.addiu, R.v0, R.v0, 7),
        ] + Asm.ret)
    #expect(cpu.r[R.v0] == 7)
}

@Test func jsubLinksPastTheDelaySlot() throws {
    let (cpu, _) = try run([
        // main:
        Asm.a(.addu, R.s0, R.lr, R.zero),  // 戻り先を退避
        Asm.j(.jsub, 16),  // f を呼ぶ (次の命令 + 16)。lr = この命令 + 8
        Asm.nop,  // 遅延スロット
        Asm.l(.addiu, R.v0, R.v0, 1),  // f から戻ってくる場所
        Asm.a(.ret, R.s0, 0, 0),
        Asm.nop,
        // f:
        Asm.l(.addiu, R.v0, R.zero, 41),
        Asm.a(.ret, R.lr, 0, 0),
        Asm.nop,
    ])
    #expect(cpu.r[R.v0] == 42)
}

@Test func sltiuZeroExtendsImmediate() throws {
    // 即値 0xffff はゼロ拡張されて 65535 として比較される
    let (cpu, _) = try run(
        [
            Asm.l(.addiu, R.a0, R.zero, 100),
            Asm.l(.sltiu, R.v0, R.a0, -1),  // 100 <u 0x0000ffff -> 1
            Asm.l(.lui, R.a1, 0, 1),  // 0x10000
            Asm.l(.sltiu, R.v1, R.a1, -1),  // 0x10000 <u 0x0000ffff -> 0
            Asm.l(.slti, R.t9, R.a0, -1),  // 100 < -1 (符号付き) -> 0
        ] + Asm.ret)
    #expect(cpu.r[R.v0] == 1)
    #expect(cpu.r[R.v1] == 0)
    #expect(cpu.r[R.t9] == 0)
}

@Test func divAndMult() throws {
    let (cpu, _) = try run(
        [
            Asm.a(.div, R.a0, R.a1, 0),
            Asm.a(.mflo, R.v0, 0, 0),
            Asm.a(.mfhi, R.v1, 0, 0),
            Asm.a(.mult, R.a0, R.a0, 0),
            Asm.a(.mfhi, R.t9, 0, 0),
        ] + Asm.ret
    ) {
        $0.setRegister(R.a0, UInt32(bitPattern: -100_000))
        $0.setRegister(R.a1, 7)
    }
    #expect(Int32(bitPattern: cpu.r[R.v0]) == -14285)
    #expect(Int32(bitPattern: cpu.r[R.v1]) == -5)
    #expect(cpu.r[R.t9] == 2)  // (100000^2) >> 32
}

@Test func putcharPortWritesOutput() throws {
    let (_, output) = try run(
        [
            Asm.l(.lui, R.a0, 0, 0xff00),
            Asm.l(.addiu, R.v0, R.zero, 0x48),  // 'H'
            Asm.l(.sb, R.v0, R.a0, 0),
            Asm.l(.addiu, R.v0, R.zero, 0x69),  // 'i'
            Asm.l(.sb, R.v0, R.a0, 0),
        ] + Asm.ret)
    #expect(output == "Hi")
}

@Test func outOfRangeAccessTraps() {
    #expect(throws: Trap.badAccess(address: 0x0010_0000, write: false)) {
        _ = try run([
            Asm.l(.lui, R.a0, 0, 0x10),
            Asm.l(.ld, R.v0, R.a0, 0),
        ])
    }
}

@Test func disassemblerMatchesLLVMSyntax() {
    #expect(
        Disassembler.disassemble(Instruction(0x09dd_fff0), pc: 0) == "addiu  $sp, $sp, -16")
    #expect(Disassembler.disassemble(Instruction(0x02ed_000c), pc: 0) == "st     $lr, 12($sp)")
    #expect(Disassembler.disassemble(Instruction(0x3ce0_0000), pc: 0) == "ret    $lr")
    #expect(
        Disassembler.disassemble(Instruction(0x3730_002c), pc: 0x20)
            == "beq    $v1, $zero, 0x00000050")
}
