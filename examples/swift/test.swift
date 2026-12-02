// バックエンドの動作確認用。Swift の主な機能を一通り使い、
// 期待値と比較して結果を表示する。全て OK なら終了コード 0。
//
// Embedded Swift なので、リフレクション (Mirror) など一部の機能は使えない。

var failures = 0

func check(_ name: StaticString, _ ok: Bool) {
    // Embedded Swift の print は引数を 1 つだけ取る
    if ok {
        print("ok   ", terminator: "")
    } else {
        print("FAIL ", terminator: "")
        failures += 1
    }
    print(name)
}

// 最適化で定数に畳み込まれないようにするための関数
@inline(never)
func opaque<T>(_ x: T) -> T { x }

// MARK: - 構造体

struct Point {
    var x: Int
    var y: Int

    func manhattan() -> Int { abs(x) + abs(y) }

    mutating func scale(by k: Int) {
        x *= k
        y *= k
    }

    static func + (a: Point, b: Point) -> Point {
        Point(x: a.x + b.x, y: a.y + b.y)
    }
}

// 4 ワードを超える構造体 (レジスタでは返せない)
struct Big {
    var a: Int, b: Int, c: Int, d: Int, e: Int, f: Int
    var sum: Int { a + b + c + d + e + f }
}

@inline(never)
func makeBig(_ n: Int) -> Big {
    Big(a: n, b: n + 1, c: n + 2, d: n + 3, e: n + 4, f: n + 5)
}

// MARK: - クラス (参照カウント、継承、動的ディスパッチ)

var liveObjects = 0

class Shape {
    let name: StaticString

    init(name: StaticString) {
        self.name = name
        liveObjects += 1
    }

    deinit { liveObjects -= 1 }

    func area() -> Int { 0 }
}

final class Rect: Shape {
    let w: Int, h: Int

    init(w: Int, h: Int) {
        self.w = w
        self.h = h
        super.init(name: "rect")
    }

    override func area() -> Int { w * h }
}

final class Square: Shape {
    let side: Int

    init(side: Int) {
        self.side = side
        super.init(name: "square")
    }

    override func area() -> Int { side * side }
}

@inline(never)
func totalArea(_ shapes: [Shape]) -> Int {
    var total = 0
    for s in shapes {
        total += s.area()  // vtable 経由の呼び出し
    }
    return total
}

// MARK: - 列挙型

enum Token: Equatable {
    case number(Int)
    case op(UInt8)
    case end
}

enum Tree {
    case leaf(Int)
    indirect case node(Tree, Tree)

    func sum() -> Int {
        switch self {
        case .leaf(let v): return v
        case .node(let l, let r): return l.sum() + r.sum()
        }
    }
}

// MARK: - プロトコルとジェネリクス

protocol Describable {
    func score() -> Int
}

extension Point: Describable {
    func score() -> Int { x * 10 + y }
}

extension Int: Describable {
    func score() -> Int { self * 2 }
}

@inline(never)
func totalScore<T: Describable>(_ items: [T]) -> Int {
    var total = 0
    for item in items { total += item.score() }
    return total
}

struct Stack<Element> {
    private var items: [Element] = []
    var count: Int { items.count }
    mutating func push(_ x: Element) { items.append(x) }
    mutating func pop() -> Element? { items.popLast() }
}

func largest<T: Comparable>(_ xs: [T]) -> T? {
    guard var best = xs.first else { return nil }
    for x in xs where x > best { best = x }
    return best
}

// MARK: - エラー処理

enum ParseError: Error, Equatable {
    case empty
    case badDigit(UInt8)
}

@inline(never)
func parseNumber(_ text: StaticString) throws(ParseError) -> Int {
    if text.utf8CodeUnitCount == 0 { throw .empty }
    var value = 0
    var p = text.utf8Start
    for _ in 0..<text.utf8CodeUnitCount {
        let c = p.pointee
        guard c >= 48 && c <= 57 else { throw .badDigit(c) }
        value = value * 10 + Int(c - 48)
        p += 1
    }
    return value
}

// 型を指定しない throws (エラーは存在型 any Error として運ばれる)
@inline(never)
func half(_ x: Int) throws -> Int {
    if x % 2 != 0 { throw ParseError.empty }
    return x / 2
}

// MARK: - 存在型 (any P): 実行時に witness table 経由で呼び出す

protocol Animal {
    func legs() -> Int
}

struct Bird: Animal {
    func legs() -> Int { 2 }
}

final class Spider: Animal {
    func legs() -> Int { 8 }
}

@inline(never)
func totalLegs(_ animals: [any Animal]) -> Int {
    var total = 0
    for a in animals { total += a.legs() }
    return total
}

// MARK: - クロージャ

@inline(never)
func makeCounter(step: Int) -> () -> Int {
    var count = 0
    return {
        count += step
        return count
    }
}

@inline(never)
func apply(_ f: (Int) -> Int, to x: Int) -> Int { f(x) }

// MARK: - 再帰

func fib(_ n: Int) -> Int { n < 2 ? n : fib(n - 1) + fib(n - 2) }

// MARK: - テスト本体

func runTests() {
    // 整数演算
    let a = opaque(100), b = opaque(7), n = opaque(-100)
    check("arithmetic", a + b == 107 && a - b == 93 && a * b == 700)
    check("division", a / b == 14 && a % b == 2 && n / b == -14 && n % b == -2)
    check("bit ops", a & b == 4 && a | b == 103 && a ^ b == 99 && a << 3 == 800 && n >> 2 == -25)
    check("compare", a > b && n < b && a >= 100 && a != b)

    // 幅の違う整数
    let u8: UInt8 = opaque(250)
    let (wrapped, overflow) = u8.addingReportingOverflow(10)
    check("uint8 overflow", wrapped == 4 && overflow)
    check("wrapping", u8 &+ 10 == 4 && Int8(truncatingIfNeeded: opaque(200)) == -56)
    let big: Int64 = opaque(0x1_0000_0005)
    check("int64", big + 3 == 0x1_0000_0008 && big * 3 == 0x3_0000_000f && big / 3 == 0x5555_5557)
    check("int64 shift", big << opaque(4) == 0x10_0000_0050 && big >> opaque(31) == 2)
    let u64: UInt64 = opaque(0xffff_ffff_ffff_fff0)
    check("uint64", u64 &+ 0x20 == 0x10 && u64 / 16 == 0x0fff_ffff_ffff_ffff)

    // 浮動小数点 (全てソフトウェア実装)
    let d = Double(opaque(3)) / 2.0
    check("double", d == 1.5 && d * 4 == 6.0 && Int(d * 1000) == 1500)
    let f = Float(opaque(10)) / 4
    check("float", f == 2.5 && Int(f * 2) == 5)

    // 構造体
    var p = Point(x: opaque(3), y: opaque(-4))
    check("struct", p.manhattan() == 7)
    p.scale(by: 2)
    let q = p + Point(x: 1, y: 1)
    check("struct mutate", q.x == 7 && q.y == -7)
    check("big struct", makeBig(opaque(10)).sum == 75)

    // タプル、オプショナル
    let (quotient, remainder) = opaque(17).quotientAndRemainder(dividingBy: 5)
    check("tuple", quotient == 3 && remainder == 2)
    let maybe: Int? = opaque(Optional(42))
    let none: Int? = opaque(Optional<Int>.none)
    check("optional", maybe == 42 && none == nil && (none ?? 7) == 7)

    // クラスと参照カウント
    do {
        let shapes: [Shape] = [Rect(w: 3, h: 4), Square(side: 5), Shape(name: "blank")]
        check("class dispatch", totalArea(shapes) == 37)
        check("class alive", liveObjects == 3)
        let extra = shapes[0]
        check("class cast", (extra as? Rect)?.w == 3 && (extra as? Square) == nil)
    }
    check("class deinit", liveObjects == 0)

    // 列挙型
    let tokens: [Token] = [.number(12), .op(43), .number(30), .end]
    var total = 0
    for t in tokens {
        if case .number(let v) = t { total += v }
    }
    check("enum payload", total == 42 && tokens[1] == .op(43) && tokens[3] == .end)
    let tree = Tree.node(.node(.leaf(1), .leaf(2)), .node(.leaf(3), .leaf(opaque(4))))
    check("indirect enum", tree.sum() == 10)

    // プロトコルとジェネリクス
    check("generic protocol", totalScore([Point(x: 1, y: 2), Point(x: 3, y: 4)]) == 46)
    check("generic int", totalScore([1, 2, 3]) == 12)
    var stack = Stack<Int>()
    for i in 1...5 { stack.push(i * i) }
    check("generic struct", stack.pop() == 25 && stack.pop() == 16 && stack.count == 3)
    check("comparable", largest([3, 9, 2, 7]) == 9 && largest([Int]()) == nil)

    // エラー処理
    do {
        check("try ok", try parseNumber("12345") == 12345)
    } catch {
        check("try ok", false)
    }
    do {
        _ = try parseNumber("12x")
        check("throw", false)
    } catch {
        check("throw", error == .badDigit(120))
    }
    let failed: Int? = try? parseNumber("")
    check("try?", failed == nil)
    do {
        let ok = try half(opaque(10))
        _ = try half(opaque(7))
        check("untyped throw", ok == 0)  // ここには来ない
    } catch let e as ParseError {
        check("untyped throw", e == .empty)
    } catch {
        check("untyped throw", false)
    }

    // 存在型と Any
    check("existential", totalLegs([Bird(), Spider(), Bird()]) == 12)
    let anything: Any = opaque(42)
    check("any cast", (anything as? Int) == 42 && (anything as? Bool) == nil)

    // クロージャ
    let counter = makeCounter(step: opaque(3))
    _ = counter()
    _ = counter()
    check("closure capture", counter() == 9)
    let offset = opaque(10)
    check("closure arg", apply({ $0 * 2 + offset }, to: 16) == 42)

    // 配列と高階関数
    var numbers = [5, 3, 8, 1, 9, 2]
    numbers.sort()
    check("array sort", numbers == [1, 2, 3, 5, 8, 9])
    let squares = numbers.map { $0 * $0 }
    let evenSum = squares.filter { $0 % 2 == 0 }.reduce(0, +)
    check("map/filter/reduce", evenSum == 4 + 64)
    numbers.append(contentsOf: [100, 200])
    numbers.removeFirst()
    check("array mutate", numbers.count == 7 && numbers.first == 2 && numbers.last == 200)
    var grid = [[Int]](repeating: [Int](repeating: 0, count: 4), count: 3)
    grid[2][3] = 7
    grid[0][1] = 5
    check("2d array", grid[2][3] + grid[0][1] + grid[1][1] == 12)

    // 辞書と集合 (ハッシュ計算)
    var ages: [Int: Int] = [:]
    for i in 0..<50 { ages[i * 7] = i }
    check("dictionary", ages[49] == 7 && ages[50] == nil && ages.count == 50)
    ages[49] = nil
    check("dictionary remove", ages[49] == nil && ages.count == 49)
    let set: Set<Int> = [1, 2, 3, 2, 1]
    check("set", set.count == 3 && set.contains(2) && !set.contains(4))

    // 文字列
    let greeting = "Hello"
    let name = "Cpu0"
    let message = greeting + ", " + name + "!"
    check("string concat", message == "Hello, Cpu0!" && message.utf8.count == 12)
    check("string interpolation", "\(a) + \(b) = \(a + b)" == "100 + 7 = 107")
    var bytes = 0
    for c in message.utf8 where c == 108 { bytes += 1 }  // 'l'
    check("string utf8", bytes == 2)

    // 条件コンパイル: ターゲットの判定
    #if arch(cpu0)
    let isCpu0 = true
    #else
    let isCpu0 = false
    #endif
    check("#if arch(cpu0)", isCpu0)

    // 浮動小数点数の文字列化 (標準ライブラリの中で 64 ビット演算を多用する)
    check("float description", "\(opaque(1.5))" == "1.5" && "\(opaque(-0.001))" == "-0.001")
    check("float description 2", "\(opaque(3.14159))" == "3.14159" && "\(opaque(1e10))" == "10000000000.0")

    // 範囲、stride、再帰
    var acc = 0
    for i in stride(from: 10, through: 1, by: -3) { acc += i }
    check("stride", acc == 10 + 7 + 4 + 1)
    check("recursion", fib(15) == 610)
}

runTests()
print("print: \(42) \(-7) \(true) \("str")")
if failures == 0 {
    print("ALL PASSED")
} else {
    print("FAILED: \(failures)")
}

// トップレベルコードの終了コードは 0 固定なので、失敗時は明示的に終了する
@_silgen_name("exit")
func exit(_ status: Int32) -> Never

if failures != 0 { exit(1) }
