// Cpu0 の命令のデコードと逆アセンブル。
//
// 命令は全て 32 ビット固定長で、形式は 3 種類:
//
//   A 型:  | op(8) | ra(4) | rb(4) | rc(4) |     cx(12)     |
//   L 型:  | op(8) | ra(4) | rb(4) |         cx(16)         |
//   J 型:  | op(8) |              cx(24)                    |
//
// LLVM 側の定義は llvm/lib/Target/Cpu0/Cpu0InstrInfo.td にあり、
// オペコードの値はそちらと一致させてある。

/// Cpu0 のオペコード (命令の上位 8 ビット)。
public enum Opcode: UInt8, Sendable {
    case nop = 0x00
    // ロード / ストア
    case ld = 0x01, st = 0x02, lb = 0x03, lbu = 0x04, sb = 0x05
    case lh = 0x06, lhu = 0x07, sh = 0x08
    // 即値演算
    case addiu = 0x09, movz = 0x0a, movn = 0x0b
    case andi = 0x0c, ori = 0x0d, xori = 0x0e, lui = 0x0f
    // レジスタ間演算
    case addu = 0x11, subu = 0x12, add = 0x13, sub = 0x14
    case clz = 0x15, clo = 0x16, mul = 0x17
    case and = 0x18, or = 0x19, xor = 0x1a, nor = 0x1b
    // シフト / ローテート
    case rol = 0x1c, ror = 0x1d, shl = 0x1e, shr = 0x1f, sra = 0x20
    case srav = 0x21, shlv = 0x22, shrv = 0x23, rolv = 0x24, rorv = 0x25
    // 比較
    case slti = 0x26, sltiu = 0x27, slt = 0x28, sltu = 0x29
    case cmp = 0x2a, cmpu = 0x2b
    // 分岐
    case jeq = 0x30, jne = 0x31, jlt = 0x32, jgt = 0x33, jle = 0x34, jge = 0x35
    case jmp = 0x36, beq = 0x37, bne = 0x38
    // 呼び出し / 復帰
    case jalr = 0x39, bal = 0x3a, jsub = 0x3b, ret = 0x3c
    // 乗除算 (結果は HI/LO)
    case mult = 0x41, multu = 0x42, div = 0x43, divu = 0x44
    case mfhi = 0x46, mflo = 0x47, mthi = 0x48, mtlo = 0x49
    // コプロセッサ 0
    case mfc0 = 0x50, mtc0 = 0x51, c0mov = 0x52
}

/// 32 ビットの命令ワードを各フィールドに分解したもの。
public struct Instruction: Sendable {
    public let word: UInt32

    public init(_ word: UInt32) { self.word = word }

    public var opcodeByte: UInt8 { UInt8(word >> 24) }
    public var opcode: Opcode? { Opcode(rawValue: opcodeByte) }

    public var ra: Int { Int((word >> 20) & 0xf) }
    public var rb: Int { Int((word >> 16) & 0xf) }
    public var rc: Int { Int((word >> 12) & 0xf) }

    /// シフト量 (A 型の下位 5 ビット)
    public var shamt: UInt32 { word & 0x1f }

    /// L 型の 16 ビット即値 (ゼロ拡張)
    public var uimm16: UInt32 { word & 0xffff }

    /// L 型の 16 ビット即値 (符号拡張)
    public var simm16: Int32 { Int32(Int16(truncatingIfNeeded: word)) }

    /// J 型の 24 ビット即値 (符号拡張)
    public var simm24: Int32 { Int32(bitPattern: word << 8) >> 8 }
}

/// 汎用レジスタ名。番号は命令中のエンコーディングと同じ。
public let registerNames = [
    "zero", "at", "v0", "v1", "a0", "a1", "t9", "t0",
    "t1", "s0", "s1", "gp", "fp", "sp", "lr", "sw",
]

/// 逆アセンブラ。出力の書式は LLVM (llvm-objdump) と揃えてある。
public enum Disassembler {
    /// - Parameters:
    ///   - pc: 命令のアドレス。分岐先の絶対アドレスを計算するのに使う。
    ///   - symbolize: アドレスからシンボル名を引く関数 (分岐先の表示用)。
    public static func disassemble(
        _ inst: Instruction, pc: UInt32,
        symbolize: (UInt32) -> String? = { _ in nil }
    ) -> String {
        guard let op = inst.opcode else {
            return ".word 0x" + hex(inst.word)
        }
        func r(_ n: Int) -> String { "$" + registerNames[n] }
        func c0(_ n: Int) -> String { n == 0 ? "$pc" : (n == 1 ? "$epc" : "$c0_\(n)") }
        let ra = r(inst.ra), rb = r(inst.rb), rc = r(inst.rc)
        // ニーモニックを 6 桁に揃える
        let mnemonic = "\(op)"
        let name = mnemonic + String(repeating: " ", count: max(0, 6 - mnemonic.count))

        func target(_ offset: Int32) -> String {
            let addr = pc &+ 4 &+ UInt32(bitPattern: offset)
            if let sym = symbolize(addr) {
                return "0x\(hex(addr)) <\(sym)>"
            }
            return "0x\(hex(addr))"
        }

        switch op {
        case .nop:
            return "nop"
        case .ld, .st, .lb, .lbu, .sb, .lh, .lhu, .sh:
            return "\(name) \(ra), \(inst.simm16)(\(rb))"
        case .addiu, .slti:
            return "\(name) \(ra), \(rb), \(inst.simm16)"
        case .andi, .ori, .xori, .sltiu:
            return "\(name) \(ra), \(rb), \(inst.uimm16)"
        case .lui:
            return "\(name) \(ra), \(inst.uimm16)"
        case .movz, .movn, .addu, .subu, .add, .sub, .mul, .and, .or, .xor, .nor,
            .srav, .shlv, .shrv, .rolv, .rorv, .slt, .sltu:
            return "\(name) \(ra), \(rb), \(rc)"
        case .clz, .clo:
            return "\(name) \(ra), \(rb)"
        case .rol, .ror, .shl, .shr, .sra:
            return "\(name) \(ra), \(rb), \(inst.shamt)"
        case .cmp, .cmpu:
            return "\(name) \(rb), \(rc)"
        case .jeq, .jne, .jlt, .jgt, .jle, .jge, .jmp, .bal, .jsub:
            return "\(name) \(target(inst.simm24))"
        case .beq, .bne:
            return "\(name) \(ra), \(rb), \(target(inst.simm16))"
        case .jalr:
            return "\(name) \(rb)"
        case .ret:
            return "\(name) \(ra)"
        case .mult, .multu, .div, .divu:
            return "\(name) \(ra), \(rb)"
        case .mfhi, .mflo, .mthi, .mtlo:
            return "\(name) \(ra)"
        case .mfc0:
            return "\(name) \(ra), \(c0(inst.rb))"
        case .mtc0:
            return "\(name) \(c0(inst.ra)), \(rb)"
        case .c0mov:
            return "\(name) \(c0(inst.ra)), \(c0(inst.rb))"
        }
    }
}

/// 8 桁の 16 進数文字列。
public func hex(_ value: UInt32) -> String {
    let s = String(value, radix: 16)
    return String(repeating: "0", count: 8 - s.count) + s
}
