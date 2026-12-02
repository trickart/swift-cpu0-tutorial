// Cpu0 の CPU 本体。1 命令ずつフェッチ・デコード・実行する。
//
// 命令の意味はオリジナルの Cpu0 の Verilog 実装 (ref/lbd/lbdex/verilog/cpu0.v
// を -D CPU0II でビルドしたもの) に合わせてある。同じプログラムが両方で
// 同じ結果になることを scripts/run-tests.sh で確認している。
//
// Verilog 実装と違う点:
//   * 割り込み・例外は実装していない
//   * RAM の範囲外アクセスや未定義命令は、黙って続行せず Trap で止める
//   * ゼロ除算の結果を LO = 0xffffffff, HI = 被除数 と決めている
//     (Verilog では不定値になる)

public final class CPU {
    // --- レジスタ ---
    /// 汎用レジスタ。r[0] は常に 0。
    public private(set) var r = [UInt32](repeating: 0, count: 16)
    public var pc: UInt32 = 0
    public var hi: UInt32 = 0
    public var lo: UInt32 = 0
    /// 例外発生時の PC (コプロセッサ 0 レジスタ 1)。
    public var epc: UInt32 = 0

    public let memory: Memory

    /// これまでに実行した命令数。
    public private(set) var instructionCount: UInt64 = 0

    /// 文字出力の行き先 (既定は標準出力)。テストで差し替えられる。
    public var putchar: (UInt8) -> Void = { _ in }
    /// 文字入力 (EOF なら nil)。
    public var getchar: () -> UInt8? = { nil }

    /// 遅延スロットの実行後に移る分岐先。
    /// 遅延スロットを持つ分岐命令が設定し、次の 1 命令の実行後に pc に入る。
    private var delayedTarget: UInt32?

    /// リセット時の LR の値 (-1)。Verilog 実装と同じ。
    /// 「負のアドレスへ分岐したらプログラム終了」という決まりなので、
    /// 最初の関数から ret $lr するとシミュレーションが終わる。
    public static let initialLR: UInt32 = 0xffff_ffff

    // レジスタ番号
    public enum Reg {
        public static let zero = 0, at = 1, v0 = 2, v1 = 3, a0 = 4, a1 = 5
        public static let t9 = 6, t0 = 7, t1 = 8, s0 = 9, s1 = 10, gp = 11
        public static let fp = 12, sp = 13, lr = 14, sw = 15
    }

    // SW (ステータスワード) のフラグビット。cmp 命令が設定する。
    enum Flag {
        static let n: UInt32 = 1 << 0  // Negative: rb < rc
        static let z: UInt32 = 1 << 1  // Zero:     rb == rc
        static let v: UInt32 = 1 << 3  // oVerflow: add/sub が溢れた
    }

    public init(memory: Memory) {
        self.memory = memory
        reset(entry: 0)

        memory.ioRead = { [unowned self] addr in
            switch addr {
            case IOPort.getchar:
                return self.getchar().map(UInt32.init) ?? 0xffff_ffff
            case IOPort.cycles:
                return UInt32(truncatingIfNeeded: self.instructionCount)
            default:
                return 0
            }
        }
        memory.ioWrite = { [unowned self] addr, value, width in
            switch addr {
            case IOPort.putchar:
                switch width {
                case 1:
                    // sb: 1 文字出力 (cpu0.v の outc)
                    self.putchar(UInt8(truncatingIfNeeded: value))
                case 4:
                    // st: 最上位バイトが 0 でなければ、上位バイトから順に
                    // 0 でないバイトを出力する (cpu0.v の outw と同じ動作)。
                    // 文字出力には sb を使うほうが素直。
                    guard value >> 24 != 0 else { break }
                    for shift in stride(from: 24, through: 0, by: -8) {
                        let byte = UInt8(truncatingIfNeeded: value >> UInt32(shift))
                        if byte != 0 { self.putchar(byte) }
                    }
                default:
                    break  // sh では何も出力されない
                }
            case IOPort.exit:
                throw Trap.exit(code: value)
            default:
                break
            }
        }
    }

    /// レジスタを初期状態に戻す。
    public func reset(entry: UInt32) {
        r = [UInt32](repeating: 0, count: 16)
        pc = entry
        hi = 0
        lo = 0
        epc = 0
        instructionCount = 0
        delayedTarget = nil
        // Verilog 実装のリセットは LR だけを設定する。SP は不定なので、
        // スタートアップコード (runtime/crt0.S) が設定しなければならない。
        r[Reg.lr] = CPU.initialLR
    }

    public func setRegister(_ index: Int, _ value: UInt32) {
        if index != 0 { r[index] = value }
    }

    /// 1 命令実行する。プログラムの終了や異常は Trap として throw する。
    public func step() throws {
        // フェッチ
        let inst = Instruction(try memory.read32(pc))

        // 次に実行する命令のアドレス。
        //   * 通常は次の命令 (pc + 4)
        //   * 直前の命令が遅延スロットつきの分岐だったら、いま実行している
        //     のが遅延スロットなので、この命令の後で分岐先へ移る
        var nextPC = delayedTarget ?? (pc &+ 4)
        delayedTarget = nil

        // デコード
        guard let op = inst.opcode else {
            throw Trap.illegalInstruction(word: inst.word)
        }
        let a = inst.ra
        let rb = r[inst.rb]
        let rc = r[inst.rc]
        let simm = UInt32(bitPattern: inst.simm16)
        let uimm = inst.uimm16

        /// 結果レジスタへの書き込み (zero レジスタへの書き込みは無視)
        func set(_ value: UInt32) {
            if a != 0 { r[a] = value }
        }
        func signed(_ x: UInt32) -> Int32 { Int32(bitPattern: x) }
        /// PC 相対の分岐先。基準は「次の命令のアドレス」。
        func branchTarget(_ offset: Int32) -> UInt32 {
            pc &+ 4 &+ UInt32(bitPattern: offset)
        }
        /// 遅延スロットつきの分岐。次の 1 命令 (遅延スロット) を実行して
        /// から target に移る。
        func branchDelayed(to target: UInt32) {
            delayedTarget = target
        }
        /// 遅延スロットつきの呼び出しの戻りアドレス (遅延スロットの次)
        let linkAddress = pc &+ 8

        // 実行
        switch op {
        case .nop:
            break

        // --- ロード / ストア: アドレスは rb + 符号拡張した 16 ビット即値 ---
        case .ld:
            set(try memory.read32(rb &+ simm))
        case .st:
            try memory.write32(rb &+ simm, r[a])
        case .lb:
            set(UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: try memory.read8(rb &+ simm)))))
        case .lbu:
            set(try memory.read8(rb &+ simm))
        case .sb:
            try memory.write8(rb &+ simm, r[a])
        case .lh:
            set(UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: try memory.read16(rb &+ simm)))))
        case .lhu:
            set(try memory.read16(rb &+ simm))
        case .sh:
            try memory.write16(rb &+ simm, r[a])

        // --- 即値演算 ---
        case .addiu:
            set(rb &+ simm)
        case .andi:
            set(rb & uimm)
        case .ori:
            set(rb | uimm)
        case .xori:
            set(rb ^ uimm)
        case .lui:
            set(uimm << 16)

        // --- 条件付き move ---
        case .movz:
            if rc == 0 { set(rb) }
        case .movn:
            if rc != 0 { set(rb) }

        // --- レジスタ間演算 ---
        case .addu:
            set(rb &+ rc)
        case .subu:
            set(rb &- rc)
        case .add:
            let (result, overflow) = signed(rb).addingReportingOverflow(signed(rc))
            set(UInt32(bitPattern: result))
            setFlag(Flag.v, overflow)
        case .sub:
            let (result, overflow) = signed(rb).subtractingReportingOverflow(signed(rc))
            set(UInt32(bitPattern: result))
            setFlag(Flag.v, overflow)
        case .clz:
            set(UInt32(rb.leadingZeroBitCount))
        case .clo:
            set(UInt32((~rb).leadingZeroBitCount))
        case .mul:
            set(rb &* rc)
        case .and:
            set(rb & rc)
        case .or:
            set(rb | rc)
        case .xor:
            set(rb ^ rc)
        case .nor:
            set(~(rb | rc))

        // --- シフト / ローテート (シフト量は下位 5 ビットのみ有効) ---
        case .rol:
            set(rotateLeft(rb, inst.shamt))
        case .ror:
            set(rotateLeft(rb, 32 &- inst.shamt))
        case .shl:
            set(rb << inst.shamt)
        case .shr:
            set(rb >> inst.shamt)
        case .sra:
            set(UInt32(bitPattern: signed(rb) >> Int32(inst.shamt)))
        case .srav:
            set(UInt32(bitPattern: signed(rb) >> Int32(rc & 31)))
        case .shlv:
            set(rb << (rc & 31))
        case .shrv:
            set(rb >> (rc & 31))
        case .rolv:
            set(rotateLeft(rb, rc))
        case .rorv:
            set(rotateLeft(rb, 32 &- (rc & 31)))

        // --- 比較 (cpu032II): 結果は 0 か 1 ---
        case .slti:
            set(signed(rb) < inst.simm16 ? 1 : 0)
        case .sltiu:
            // 即値はゼロ拡張する (MIPS は符号拡張するが、cpu0.v はゼロ拡張)
            set(rb < uimm ? 1 : 0)
        case .slt:
            set(signed(rb) < signed(rc) ? 1 : 0)
        case .sltu:
            set(rb < rc ? 1 : 0)

        // --- 比較 (cpu032I): 結果は SW のフラグ ---
        case .cmp:
            setFlag(Flag.n, signed(rb) < signed(rc))
            setFlag(Flag.z, rb == rc)
        case .cmpu:
            setFlag(Flag.n, rb < rc)
            setFlag(Flag.z, rb == rc)

        // --- 分岐 (cpu032I): SW のフラグを見る。遅延スロットあり ---
        case .jeq:
            if flag(Flag.z) { branchDelayed(to: branchTarget(inst.simm24)) }
        case .jne:
            if !flag(Flag.z) { branchDelayed(to: branchTarget(inst.simm24)) }
        case .jlt:
            if flag(Flag.n) { branchDelayed(to: branchTarget(inst.simm24)) }
        case .jgt:
            if !flag(Flag.n) && !flag(Flag.z) { branchDelayed(to: branchTarget(inst.simm24)) }
        case .jle:
            if flag(Flag.n) || flag(Flag.z) { branchDelayed(to: branchTarget(inst.simm24)) }
        case .jge:
            if !flag(Flag.n) { branchDelayed(to: branchTarget(inst.simm24)) }

        // --- 分岐 ---
        case .jmp:
            // jmp だけは遅延スロットを持たず、すぐに分岐する
            nextPC = branchTarget(inst.simm24)
        case .beq:
            if r[a] == rb { branchDelayed(to: branchTarget(inst.simm16)) }
        case .bne:
            if r[a] != rb { branchDelayed(to: branchTarget(inst.simm16)) }

        // --- 呼び出し / 復帰 ---
        case .jsub:
            r[Reg.lr] = linkAddress
            branchDelayed(to: branchTarget(inst.simm24))
        case .bal:
            // bal は遅延スロットを持たない
            r[Reg.lr] = pc &+ 4
            nextPC = branchTarget(inst.simm24)
        case .jalr:
            // rb を読んでから ra に戻りアドレスを書く (ra == rb でも正しく動く)
            branchDelayed(to: rb)
            set(linkAddress)
        case .ret:
            branchDelayed(to: r[a])

        // --- 乗除算: 結果は HI/LO ---
        case .mult:
            let product = Int64(signed(r[a])) * Int64(signed(rb))
            hi = UInt32(truncatingIfNeeded: product >> 32)
            lo = UInt32(truncatingIfNeeded: product)
        case .multu:
            let product = UInt64(r[a]) * UInt64(rb)
            hi = UInt32(truncatingIfNeeded: product >> 32)
            lo = UInt32(truncatingIfNeeded: product)
        case .div:
            let x = signed(r[a]), y = signed(rb)
            if y == 0 {
                lo = 0xffff_ffff
                hi = r[a]
            } else if x == Int32.min && y == -1 {
                // 唯一オーバーフローする組み合わせ
                lo = r[a]
                hi = 0
            } else {
                lo = UInt32(bitPattern: x / y)
                hi = UInt32(bitPattern: x % y)
            }
        case .divu:
            if rb == 0 {
                lo = 0xffff_ffff
                hi = r[a]
            } else {
                lo = r[a] / rb
                hi = r[a] % rb
            }
        case .mfhi:
            set(hi)
        case .mflo:
            set(lo)
        case .mthi:
            hi = r[a]
        case .mtlo:
            lo = r[a]

        // --- コプロセッサ 0 (レジスタ 0 = PC, 1 = EPC) ---
        case .mfc0:
            set(readC0(inst.rb))
        case .mtc0:
            writeC0(a, rb, &nextPC)
        case .c0mov:
            writeC0(a, readC0(inst.rb), &nextPC)
        }

        pc = nextPC
        instructionCount &+= 1

        // 負のアドレス (最上位ビットが 1) へ分岐したらプログラム終了。
        // cpu0.v の「RET to PC < 0, finished!」と同じ条件。
        // 終了コードとして v0 を返すのは、このシミュレータ独自の拡張。
        if pc & 0x8000_0000 != 0 {
            throw Trap.exit(code: r[Reg.v0])
        }
    }

    /// Trap が起きるか上限に達するまで実行する。
    /// - Returns: 止まった理由。上限に達した場合は nil。
    public func run(maxInstructions: UInt64 = .max) -> Trap? {
        do {
            while instructionCount < maxInstructions {
                try step()
            }
            return nil
        } catch let trap as Trap {
            return trap
        } catch {
            fatalError("unexpected error: \(error)")
        }
    }

    // --- 補助 ---

    private func rotateLeft(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        let n = amount & 31
        return n == 0 ? value : (value << n) | (value >> (32 - n))
    }

    private func flag(_ bit: UInt32) -> Bool { r[Reg.sw] & bit != 0 }

    private func setFlag(_ bit: UInt32, _ on: Bool) {
        if on { r[Reg.sw] |= bit } else { r[Reg.sw] &= ~bit }
    }

    private func readC0(_ index: Int) -> UInt32 {
        switch index {
        case 0: return pc &+ 4
        case 1: return epc
        default: return 0
        }
    }

    private func writeC0(_ index: Int, _ value: UInt32, _ nextPC: inout UInt32) {
        switch index {
        case 0: nextPC = value
        case 1: epc = value
        default: break
        }
    }
}
