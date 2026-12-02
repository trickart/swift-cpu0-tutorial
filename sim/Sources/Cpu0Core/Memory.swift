// シミュレータのメモリ。
//
// オリジナルの Verilog 実装 (cpu0.v の memory0 モジュール) に合わせてある。
//
//   0x0000_0000 ..< size   RAM (既定 16MB。リトルエンディアン)
//   0xFF00_0000            文字出力ポート
//   0xFF00_0004 以降       このシミュレータ独自のポート (下記 IOPort)

/// メモリマップド I/O のアドレス。
public enum IOPort {
    /// 書き込み: 文字を標準出力に出す。**Verilog 実装と共通。**
    ///   sb (1 バイト書き込み): その 1 文字を出力する
    ///   st (4 バイト書き込み): 上位バイトから順に最大 4 文字を出力する
    public static let putchar: UInt32 = 0xff00_0000

    // --- ここから下はこのシミュレータ独自の拡張 ---
    // Verilog 実装では RAM の範囲外なので、書き込みは単に無視される。

    /// 書き込み: 書いた値を終了コードとしてシミュレーションを終える。
    public static let exit: UInt32 = 0xff00_0004
    /// 読み出し: 標準入力から 1 バイト読む (EOF なら 0xffffffff)。
    public static let getchar: UInt32 = 0xff00_0008
    /// 読み出し: これまでに実行した命令数の下位 32 ビット。
    public static let cycles: UInt32 = 0xff00_000c

    static let base: UInt32 = 0xff00_0000
}

/// CPU の実行を止める理由。
public enum Trap: Error, Equatable, Sendable {
    /// プログラムが終了した (負のアドレスへの分岐、または exit ポートへの
    /// 書き込み)。
    case exit(code: UInt32)
    /// RAM の範囲外へのアクセス。
    case badAccess(address: UInt32, write: Bool)
    /// 未定義のオペコード。
    case illegalInstruction(word: UInt32)
}

public final class Memory {
    public let size: UInt32

    /// 何も書かれていないメモリの値。Verilog 実装の MEMEMPTY と同じ 0xFF。
    /// 0 ではないので、初期化し忘れた変数を読むバグに気付きやすい。
    public static let emptyByte: UInt8 = 0xff

    /// I/O ポートへのアクセスを処理するフック (CPU が設定する)。
    /// width は書き込み/読み出しのバイト数。
    var ioRead: (UInt32) -> UInt32 = { _ in 0 }
    var ioWrite: (UInt32, UInt32, Int) throws -> Void = { _, _, _ in }

    private let bytes: UnsafeMutablePointer<UInt8>

    public init(size: UInt32) {
        self.size = size
        bytes = .allocate(capacity: Int(size))
        bytes.initialize(repeating: Memory.emptyByte, count: Int(size))
    }

    deinit { bytes.deallocate() }

    @inline(__always)
    private func check(_ addr: UInt32, _ width: UInt32, write: Bool) throws {
        // addr + width のオーバーフローも弾くため UInt64 で比較する
        if UInt64(addr) + UInt64(width) > UInt64(size) {
            throw Trap.badAccess(address: addr, write: write)
        }
    }

    // --- 読み出し (リトルエンディアン: 下位バイトが小さいアドレス) ---

    public func read8(_ addr: UInt32) throws -> UInt32 {
        if addr >= IOPort.base { return ioRead(addr) & 0xff }
        try check(addr, 1, write: false)
        return UInt32(bytes[Int(addr)])
    }

    public func read16(_ addr: UInt32) throws -> UInt32 {
        if addr >= IOPort.base { return ioRead(addr) & 0xffff }
        try check(addr, 2, write: false)
        let a = Int(addr)
        return UInt32(bytes[a]) | UInt32(bytes[a + 1]) << 8
    }

    public func read32(_ addr: UInt32) throws -> UInt32 {
        if addr >= IOPort.base { return ioRead(addr) }
        try check(addr, 4, write: false)
        let a = Int(addr)
        return UInt32(bytes[a]) | UInt32(bytes[a + 1]) << 8
            | UInt32(bytes[a + 2]) << 16 | UInt32(bytes[a + 3]) << 24
    }

    // --- 書き込み ---

    public func write8(_ addr: UInt32, _ value: UInt32) throws {
        if addr >= IOPort.base { return try ioWrite(addr, value & 0xff, 1) }
        try check(addr, 1, write: true)
        bytes[Int(addr)] = UInt8(truncatingIfNeeded: value)
    }

    public func write16(_ addr: UInt32, _ value: UInt32) throws {
        if addr >= IOPort.base { return try ioWrite(addr, value & 0xffff, 2) }
        try check(addr, 2, write: true)
        let a = Int(addr)
        bytes[a] = UInt8(truncatingIfNeeded: value)
        bytes[a + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    public func write32(_ addr: UInt32, _ value: UInt32) throws {
        if addr >= IOPort.base { return try ioWrite(addr, value, 4) }
        try check(addr, 4, write: true)
        let a = Int(addr)
        for i in 0..<4 {
            bytes[a + i] = UInt8(truncatingIfNeeded: value >> UInt32(i * 8))
        }
    }

    /// プログラムのロード用。生のバイト列を書き込む。
    public func load(_ data: some Collection<UInt8>, at addr: UInt32) throws {
        guard UInt64(addr) + UInt64(data.count) <= UInt64(size) else {
            throw Trap.badAccess(address: addr, write: true)
        }
        var a = Int(addr)
        for byte in data {
            bytes[a] = byte
            a += 1
        }
    }
}
