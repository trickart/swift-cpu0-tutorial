// Swift の機能が Cpu0 のどんな命令になるかを観察するための小さな例。
//
//   scripts/cpu0-swiftc -emit-assembly ... ではなく、次のコマンドで
//   アセンブリを直接見る (docs/11-swift.md 参照):
//
//   build/swift/bin/swiftc -target cpu0el-none-none-elf \
//       -enable-experimental-feature Embedded -wmo -Osize \
//       -parse-as-library -emit-assembly examples/swift/abi.swift -o -

// --- ただの関数: C と同じく a0, a1 で受けて v0 で返す ---
@inline(never)
public func add(_ a: Int, _ b: Int) -> Int {
    a &+ b
}

// --- オーバーフロー検査つきの加算 (Swift の既定) ---
@inline(never)
public func checkedAdd(_ a: Int, _ b: Int) -> Int {
    a + b
}

// --- 2 ワードの構造体を返す: v0, v1 で返る ---
public struct Pair {
    public var first: Int
    public var second: Int
}

@inline(never)
public func makePair(_ x: Int) -> Pair {
    Pair(first: x, second: x &* 2)
}

// --- メソッド: self は s0 (swiftself) で渡される ---
public final class Counter {
    var value: Int = 0

    @inline(never)
    public func increment(by n: Int) -> Int {
        value &+= n
        return value
    }
}

// --- エラーを投げる関数: エラーは s1 (swifterror) で返る ---
public enum MyError: Error {
    case negative
}

@inline(never)
public func checkPositive(_ x: Int) throws(MyError) -> Int {
    if x < 0 { throw .negative }
    return x
}

@inline(never)
public func callThrowing(_ x: Int) -> Int {
    do {
        return try checkPositive(x)
    } catch {
        return -1
    }
}
