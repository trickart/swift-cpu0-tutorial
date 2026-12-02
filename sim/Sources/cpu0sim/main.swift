// cpu0sim: Cpu0 シミュレータのコマンドラインツール。
//
//   cpu0sim [オプション] program.elf
//
// 詳しい使い方は `cpu0sim --help` と docs/ を参照。

import Cpu0Core
import Foundation

// MARK: - コマンドライン引数

struct Options {
    var path: String?
    var trace = false
    var debug = false
    var stats = false
    var memorySize: UInt32 = 16 * 1024 * 1024
    var maxInstructions: UInt64 = .max
    var breakpoints: [String] = []
}

let usage = """
    使い方: cpu0sim [オプション] program.elf

    オプション:
      -t, --trace          実行した命令と、変化したレジスタを 1 行ずつ表示する
      -d, --debug          対話デバッガで起動する (起動後 help でコマンド一覧)
      -b, --break <位置>   ブレークポイントを設定して対話デバッガで起動する
                           (位置はアドレスまたはシンボル名。複数指定可)
      -s, --stats          終了時に実行命令数を表示する
      -m, --memory <MB>    メモリサイズ (既定 16)
      -n, --max <命令数>   指定した命令数を実行したら打ち切る
      -h, --help           このヘルプ

    メモリマップド I/O:
      0xff000000  書き込み: 文字出力 (Verilog 実装と共通)
      0xff000004  書き込み: 書いた値を終了コードにして終了  (以下は独自拡張)
      0xff000008  読み出し: 1 文字入力 (EOF は 0xffffffff)
      0xff00000c  読み出し: 実行済み命令数

    プログラムは、負のアドレスへ分岐する (リセット直後の lr = -1 へ ret する)
    か、0xff000004 に書き込むと終了する。
    終了コード: プログラムの終了コード。シミュレータ自身のエラーは 125 以上。
    """

func fail(_ message: String, code: Int32 = 125) -> Never {
    FileHandle.standardError.write(Data(("cpu0sim: " + message + "\n").utf8))
    exit(code)
}

func parseOptions() -> Options {
    var options = Options()
    var args = CommandLine.arguments.dropFirst().makeIterator()
    func value(for flag: String) -> String {
        guard let v = args.next() else { fail("\(flag) には値が必要です") }
        return v
    }
    while let arg = args.next() {
        switch arg {
        case "-t", "--trace": options.trace = true
        case "-d", "--debug": options.debug = true
        case "-s", "--stats": options.stats = true
        case "-b", "--break":
            options.breakpoints.append(value(for: arg))
            options.debug = true
        case "-m", "--memory":
            guard let mb = UInt32(value(for: arg)), mb > 0, mb <= 2048 else {
                fail("メモリサイズは 1〜2048 (MB) で指定してください")
            }
            options.memorySize = mb * 1024 * 1024
        case "-n", "--max":
            guard let n = UInt64(value(for: arg)) else { fail("命令数が不正です") }
            options.maxInstructions = n
        case "-h", "--help":
            print(usage)
            exit(0)
        default:
            if arg.hasPrefix("-") { fail("不明なオプション: \(arg)\n\n\(usage)") }
            if options.path != nil { fail("プログラムは 1 つだけ指定してください") }
            options.path = arg
        }
    }
    return options
}

// MARK: - 表示用の補助

/// 標準エラーに 1 行出力する (プログラム自身の出力と混ざらないようにする)。
func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func parseNumber(_ text: String) -> UInt32? {
    if text.hasPrefix("0x") || text.hasPrefix("0X") {
        return UInt32(text.dropFirst(2), radix: 16)
    }
    return UInt32(text)
}

/// シミュレータ本体と表示をまとめたもの。
final class Session {
    let cpu: CPU
    let symbols: SymbolTable
    var breakpoints: Set<UInt32> = []

    init(cpu: CPU, symbols: SymbolTable) {
        self.cpu = cpu
        self.symbols = symbols
    }

    /// "0x1234" や "main"、"main+8" をアドレスに変換する。
    func resolve(_ text: String) -> UInt32? {
        if let n = parseNumber(text) { return n }
        if let plus = text.firstIndex(of: "+"),
            let base = symbols.lookup(name: String(text[..<plus])),
            let offset = parseNumber(String(text[text.index(after: plus)...]))
        {
            return base.address &+ offset
        }
        return symbols.lookup(name: text)?.address
    }

    func disassemble(at addr: UInt32) -> String {
        guard let word = try? cpu.memory.read32(addr) else {
            return "\(hex(addr)):  <読み出せないアドレス>"
        }
        let text = Disassembler.disassemble(
            Instruction(word), pc: addr, symbolize: { self.symbols.describe($0) })
        return "\(hex(addr)):  \(hex(word))  \(text)"
    }

    func registerDump() -> String {
        var lines: [String] = []
        for row in 0..<4 {
            let cells = (0..<4).map { col -> String in
                let i = row * 4 + col
                let name = registerNames[i].padding(toLength: 4, withPad: " ", startingAt: 0)
                return "\(name) \(hex(cpu.r[i]))"
            }
            lines.append("  " + cells.joined(separator: "   "))
        }
        let where_ = symbols.describe(cpu.pc).map { " <\($0)>" } ?? ""
        lines.append("  pc   \(hex(cpu.pc))\(where_)   hi \(hex(cpu.hi))   lo \(hex(cpu.lo))")
        return lines.joined(separator: "\n")
    }

    /// 1 命令実行し、trace が有効なら命令とレジスタの変化を表示する。
    func step(trace: Bool) throws {
        guard trace else { return try cpu.step() }

        let pc = cpu.pc
        if let name = symbols.functionStarting(at: pc) {
            log("\n<\(name)>:")
        }
        let line = disassemble(at: pc)
        let before = cpu.r
        let (hi, lo) = (cpu.hi, cpu.lo)

        defer {
            // 変化したレジスタだけを右側に並べる
            var changes: [String] = []
            for i in 0..<16 where cpu.r[i] != before[i] {
                changes.append("\(registerNames[i])=\(hex(cpu.r[i]))")
            }
            if cpu.hi != hi { changes.append("hi=\(hex(cpu.hi))") }
            if cpu.lo != lo { changes.append("lo=\(hex(cpu.lo))") }
            let padded = line.padding(toLength: 52, withPad: " ", startingAt: 0)
            log(changes.isEmpty ? line : "\(padded) # \(changes.joined(separator: " "))")
        }
        try cpu.step()
    }

    /// Trap の内容を表示し、プロセスの終了コードを返す。
    func report(_ trap: Trap) -> Int32 {
        switch trap {
        case .exit(let code):
            return Int32(truncatingIfNeeded: code & 0xff)
        case .badAccess(let address, let write):
            log("\ncpu0sim: 不正なメモリ\(write ? "書き込み" : "読み出し"): アドレス 0x\(hex(address))")
        case .illegalInstruction(let word):
            log("\ncpu0sim: 未定義の命令: 0x\(hex(word))")
        }
        log("  " + disassemble(at: cpu.pc))
        log(registerDump())
        return 126
    }
}

// MARK: - 対話デバッガ

extension Session {
    static let debuggerHelp = """
        コマンド (括弧内は省略形):
          step [n]        (s)  n 命令実行する (既定 1)
          next            (n)  1 命令実行する。jsub/jalr は呼び出し先から戻るまで進める
          continue        (c)  ブレークポイントか終了まで実行する
          break <位置>    (b)  ブレークポイントを設定する (アドレス / シンボル / シンボル+オフセット)
          delete <位置>   (d)  ブレークポイントを解除する
          info            (i)  ブレークポイント一覧
          regs            (r)  レジスタを表示する
          mem <位置> [n]  (m)  メモリを n ワード表示する (既定 8)
          disas [位置] [n](x)  逆アセンブルする (既定は pc から 8 命令)
          sym <名前>           シンボルのアドレスを表示する
          trace on|off    (t)  実行時のトレース表示を切り替える
          quit            (q)  終了する
        空行は直前のコマンドを繰り返す。
        """

    /// 対話デバッガのメインループ。終了コードを返す。
    func debugLoop(trace initialTrace: Bool, maxInstructions: UInt64) -> Int32 {
        var trace = initialTrace
        var lastCommand = "step"
        log("cpu0sim デバッガ (help でコマンド一覧)")
        log(disassemble(at: cpu.pc))

        /// ブレークポイントか Trap まで実行する。Trap なら終了コードを返す。
        func run(until stop: (UInt32) -> Bool) -> Int32? {
            do {
                // 現在位置がブレークポイントでも、まず 1 命令は進める
                try step(trace: trace)
                while !stop(cpu.pc) {
                    if cpu.instructionCount >= maxInstructions {
                        log("命令数の上限に達しました")
                        break
                    }
                    try step(trace: trace)
                }
                return nil
            } catch let trap as Trap {
                if case .exit(let code) = trap {
                    log("プログラムが終了しました (終了コード \(code))")
                }
                return report(trap)
            } catch {
                fatalError("\(error)")
            }
        }

        while true {
            FileHandle.standardError.write(Data("(cpu0) ".utf8))
            guard var line = readLine() else { return 0 }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { line = lastCommand } else { lastCommand = line }
            let words = line.split(separator: " ").map(String.init)
            guard let command = words.first else { continue }
            let args = Array(words.dropFirst())

            switch command {
            case "s", "step":
                let n = args.first.flatMap { Int($0) } ?? 1
                var remaining = n
                if let code = run(until: { _ in
                    remaining -= 1
                    return remaining <= 0
                }) {
                    return code
                }
                log(disassemble(at: cpu.pc))

            case "n", "next":
                // 呼び出し命令なら、その次の命令に戻ってくるまで実行する
                let pc = cpu.pc
                let op = (try? cpu.memory.read32(pc)).flatMap { Instruction($0).opcode }
                let isCall = op == .jsub || op == .jalr || op == .bal
                // 戻ってくるのは遅延スロットの次 (bal だけは遅延スロットなし)
                let returnAddress = pc &+ (op == .bal ? 4 : 8)
                let sp = cpu.r[CPU.Reg.sp]
                if let code = run(until: { now in
                    !isCall || (now == returnAddress && self.cpu.r[CPU.Reg.sp] >= sp)
                        || self.breakpoints.contains(now)
                }) {
                    return code
                }
                log(disassemble(at: cpu.pc))

            case "c", "continue":
                if let code = run(until: { self.breakpoints.contains($0) }) {
                    return code
                }
                log("ブレークポイントで停止:")
                log(disassemble(at: cpu.pc))

            case "b", "break":
                guard let text = args.first, let addr = resolve(text) else {
                    log("位置を解決できません")
                    continue
                }
                breakpoints.insert(addr)
                log("ブレークポイント: 0x\(hex(addr))" + (symbols.describe(addr).map { " <\($0)>" } ?? ""))

            case "d", "delete":
                guard let text = args.first, let addr = resolve(text) else {
                    log("位置を解決できません")
                    continue
                }
                log(breakpoints.remove(addr) == nil ? "そこにブレークポイントはありません" : "解除しました")

            case "i", "info":
                if breakpoints.isEmpty { log("ブレークポイントはありません") }
                for addr in breakpoints.sorted() {
                    log("  0x\(hex(addr))" + (symbols.describe(addr).map { " <\($0)>" } ?? ""))
                }

            case "r", "regs":
                log(registerDump())

            case "m", "mem":
                guard let text = args.first, let start = resolve(text) else {
                    log("位置を解決できません")
                    continue
                }
                let count = args.dropFirst().first.flatMap { Int($0) } ?? 8
                for i in 0..<count {
                    let addr = start &+ UInt32(i * 4)
                    if let word = try? cpu.memory.read32(addr) {
                        // 表示可能な文字はそのまま見せる
                        let chars = (0..<4).map { j -> Character in
                            let byte = UInt8((try? cpu.memory.read8(addr &+ UInt32(j))) ?? 0)
                            return (0x20..<0x7f).contains(byte) ? Character(UnicodeScalar(byte)) : "."
                        }
                        log("  \(hex(addr)):  \(hex(word))  \(String(chars))")
                    } else {
                        log("  \(hex(addr)):  <読み出せないアドレス>")
                    }
                }

            case "x", "disas":
                let start = args.first.flatMap { resolve($0) } ?? cpu.pc
                let count = args.dropFirst().first.flatMap { Int($0) } ?? 8
                for i in 0..<count {
                    let addr = start &+ UInt32(i * 4)
                    if let name = symbols.functionStarting(at: addr) { log("<\(name)>:") }
                    log((addr == cpu.pc ? "=> " : "   ") + disassemble(at: addr))
                }

            case "sym":
                guard let name = args.first, let symbol = symbols.lookup(name: name) else {
                    log("シンボルが見つかりません")
                    continue
                }
                log("  \(symbol.name) = 0x\(hex(symbol.address)) (サイズ \(symbol.size))")

            case "t", "trace":
                trace = args.first.map { $0 == "on" } ?? !trace
                log("トレース: \(trace ? "on" : "off")")

            case "q", "quit":
                return 0

            case "h", "help", "?":
                log(Session.debuggerHelp)

            default:
                log("不明なコマンド: \(command) (help でコマンド一覧)")
            }
        }
    }
}

// MARK: - メイン

/// プログラムの出力をためておき、改行ごとと終了時に標準出力へ書き出す。
final class OutputBuffer {
    private var bytes: [UInt8] = []

    func append(_ byte: UInt8, flushNow: Bool) {
        bytes.append(byte)
        if flushNow || byte == UInt8(ascii: "\n") { flush() }
    }

    func flush() {
        guard !bytes.isEmpty else { return }
        FileHandle.standardOutput.write(Data(bytes))
        bytes.removeAll(keepingCapacity: true)
    }
}

func main() -> Int32 {
    let options = parseOptions()
    guard let path = options.path else { fail("プログラムを指定してください\n\n\(usage)") }
    guard let data = FileManager.default.contents(atPath: path) else {
        fail("ファイルを開けません: \(path)")
    }

    // ELF を読んでメモリに配置する
    let image: ELFImage
    do {
        image = try ELFImage(bytes: [UInt8](data))
    } catch {
        fail("\(path): \(error)")
    }

    let memory = Memory(size: options.memorySize)
    do {
        try image.load(into: memory)
    } catch {
        fail("\(path): プログラムがメモリ (\(options.memorySize / 1024 / 1024) MB) に収まりません")
    }

    let cpu = CPU(memory: memory)
    cpu.reset(entry: image.entry)

    // 入出力ポートを標準入出力につなぐ
    let output = OutputBuffer()
    let unbuffered = options.trace || options.debug
    cpu.putchar = { output.append($0, flushNow: unbuffered) }
    cpu.getchar = { FileHandle.standardInput.readData(ofLength: 1).first }

    let session = Session(cpu: cpu, symbols: SymbolTable(image.symbols))
    for text in options.breakpoints {
        guard let addr = session.resolve(text) else {
            fail("ブレークポイントの位置を解決できません: \(text)")
        }
        session.breakpoints.insert(addr)
    }

    var exitCode: Int32 = 0
    if options.debug {
        exitCode = session.debugLoop(
            trace: options.trace, maxInstructions: options.maxInstructions)
    } else {
        do {
            if options.trace {
                while cpu.instructionCount < options.maxInstructions {
                    try session.step(trace: true)
                }
            } else if let trap = cpu.run(maxInstructions: options.maxInstructions) {
                throw trap
            }
            output.flush()
            log("cpu0sim: 命令数の上限 (\(options.maxInstructions)) に達したので打ち切りました")
            log(session.registerDump())
            exitCode = 124
        } catch let trap as Trap {
            output.flush()
            exitCode = session.report(trap)
        } catch {
            fatalError("\(error)")
        }
    }

    output.flush()
    if options.stats {
        log("cpu0sim: \(cpu.instructionCount) 命令を実行しました")
    }
    return exitCode
}

exit(main())
