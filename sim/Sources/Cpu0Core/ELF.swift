// ELF32 実行ファイルの読み込み。
//
// 必要最小限だけを読む:
//   * ELF ヘッダ       : エンディアン、エントリポイント
//   * プログラムヘッダ : メモリに配置するセグメント (PT_LOAD)
//   * シンボルテーブル : トレースやデバッガでアドレスを名前で表示するため

public struct ELFError: Error, CustomStringConvertible {
    public let description: String
}

public struct Symbol: Sendable {
    public let name: String
    public let address: UInt32
    public let size: UInt32
    public let isFunction: Bool
}

public struct ELFImage: Sendable {
    public struct Segment: Sendable {
        public let address: UInt32
        public let data: [UInt8]
        /// メモリ上のサイズ。data より大きい分は 0 で埋める (.bss)。
        public let memorySize: UInt32
    }

    public let entry: UInt32
    public let segments: [Segment]
    /// アドレス順に並んだシンボル。
    public let symbols: [Symbol]

    /// Cpu0 の e_machine 値 (llvm/BinaryFormat/ELF.h の EM_CPU0)。
    public static let machineCpu0: UInt32 = 999

    public init(bytes: [UInt8]) throws {
        guard bytes.count >= 52, bytes[0] == 0x7f, bytes[1] == UInt8(ascii: "E"),
            bytes[2] == UInt8(ascii: "L"), bytes[3] == UInt8(ascii: "F")
        else {
            throw ELFError(description: "not an ELF file")
        }
        guard bytes[4] == 1 else {
            throw ELFError(description: "not a 32-bit ELF file")
        }
        guard bytes[5] == 1 else {
            throw ELFError(description: "big-endian ELF is not supported (use cpu0el)")
        }
        let le = true

        // エンディアンに従って整数を読むヘルパ
        func u16(_ off: Int) throws -> UInt32 {
            guard off + 2 <= bytes.count else { throw ELFError(description: "truncated ELF file") }
            let b0 = UInt32(bytes[off]), b1 = UInt32(bytes[off + 1])
            return le ? (b1 << 8 | b0) : (b0 << 8 | b1)
        }
        func u32(_ off: Int) throws -> UInt32 {
            guard off + 4 <= bytes.count else { throw ELFError(description: "truncated ELF file") }
            let b = (0..<4).map { UInt32(bytes[off + $0]) }
            return le
                ? (b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0])
                : (b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3])
        }

        // --- ELF ヘッダ ---
        let type = try u16(16)
        let machine = try u16(18)
        guard type == 2 else {
            throw ELFError(
                description: "not an executable (e_type=\(type)); "
                    + "link the object file with ld.lld first")
        }
        guard machine == ELFImage.machineCpu0 else {
            throw ELFError(description: "not a Cpu0 executable (e_machine=\(machine))")
        }
        entry = try u32(24)
        let phoff = Int(try u32(28))
        let shoff = Int(try u32(32))
        let phentsize = Int(try u16(42))
        let phnum = Int(try u16(44))
        let shentsize = Int(try u16(46))
        let shnum = Int(try u16(48))

        // --- プログラムヘッダ: PT_LOAD セグメントを集める ---
        var segments: [Segment] = []
        for i in 0..<phnum {
            let ph = phoff + i * phentsize
            let ptype = try u32(ph)
            guard ptype == 1 else { continue }  // PT_LOAD
            let offset = Int(try u32(ph + 4))
            let vaddr = try u32(ph + 8)
            let filesz = Int(try u32(ph + 16))
            let memsz = try u32(ph + 20)
            guard offset + filesz <= bytes.count else {
                throw ELFError(description: "segment \(i) is out of file bounds")
            }
            segments.append(
                Segment(
                    address: vaddr, data: Array(bytes[offset..<offset + filesz]),
                    memorySize: memsz))
        }
        self.segments = segments

        // --- セクションヘッダ: シンボルテーブル (SHT_SYMTAB) を探す ---
        var symbols: [Symbol] = []
        for i in 0..<shnum {
            let sh = shoff + i * shentsize
            guard try u32(sh + 4) == 2 else { continue }  // SHT_SYMTAB
            let symOff = Int(try u32(sh + 16))
            let symSize = Int(try u32(sh + 20))
            let strIndex = Int(try u32(sh + 24))  // 対応する文字列テーブル
            let strSh = shoff + strIndex * shentsize
            let strOff = Int(try u32(strSh + 16))
            let strSize = Int(try u32(strSh + 20))

            func name(at index: Int) -> String {
                var end = strOff + index
                let limit = min(strOff + strSize, bytes.count)
                guard end < limit else { return "" }
                while end < limit && bytes[end] != 0 { end += 1 }
                return String(decoding: bytes[(strOff + index)..<end], as: UTF8.self)
            }

            // Elf32_Sym は 16 バイト
            for s in stride(from: symOff, to: symOff + symSize, by: 16) {
                let nameIndex = Int(try u32(s))
                let value = try u32(s + 4)
                let size = try u32(s + 8)
                let info = bytes[s + 12]
                let shndx = try u16(s + 14)
                let symType = info & 0xf
                // 未定義シンボル、セクション/ファイル名シンボルは除く
                guard nameIndex != 0, shndx != 0, symType <= 2 else { continue }
                let n = name(at: nameIndex)
                // リンカやコンパイラが作るローカルラベル (.L...) は除く
                guard !n.isEmpty, !n.hasPrefix(".L") else { continue }
                symbols.append(
                    Symbol(name: n, address: value, size: size, isFunction: symType == 2))
            }
        }
        self.symbols = symbols.sorted { $0.address < $1.address }
    }

    /// セグメントをメモリに配置する。
    public func load(into memory: Memory) throws {
        for segment in segments {
            try memory.load(segment.data, at: segment.address)
            // .bss は Memory が 0 で初期化済みなので何もしなくてよい
        }
    }
}

/// アドレス <-> シンボル名の検索。
public struct SymbolTable: Sendable {
    public let symbols: [Symbol]
    private let functions: [Symbol]
    private let byName: [String: Symbol]

    public init(_ symbols: [Symbol]) {
        self.symbols = symbols
        functions = symbols.filter(\.isFunction)
        byName = Dictionary(symbols.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public func lookup(name: String) -> Symbol? { byName[name] }

    /// addr を含む関数を探し、"main+0x10" の形の文字列を返す。
    public func describe(_ addr: UInt32) -> String? {
        // addr 以下で最大のアドレスを持つ関数を二分探索
        var low = 0
        var high = functions.count
        while low < high {
            let mid = (low + high) / 2
            if functions[mid].address <= addr { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let f = functions[low - 1]
        let offset = addr - f.address
        // サイズ情報があればその範囲内だけを対象にする
        if f.size != 0 && offset >= f.size { return nil }
        if f.size == 0 && offset > 0x10000 { return nil }
        return offset == 0 ? f.name : "\(f.name)+0x\(String(offset, radix: 16))"
    }

    /// ちょうどそのアドレスから始まる関数の名前。
    public func functionStarting(at addr: UInt32) -> String? {
        var low = 0
        var high = functions.count
        while low < high {
            let mid = (low + high) / 2
            if functions[mid].address < addr { low = mid + 1 } else { high = mid }
        }
        return low < functions.count && functions[low].address == addr
            ? functions[low].name : nil
    }
}
