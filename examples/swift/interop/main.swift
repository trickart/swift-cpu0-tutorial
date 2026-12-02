// Swift と C の相互呼び出し。
//
// 両者は同じ C の呼出規約 (a0/a1 とスタック) でつながる。Swift コンパイラは
// 内蔵の clang を使って bridge.h を読み、構造体のレイアウトや引数の渡し方を
// C コンパイラと一致させる。

// C から呼べる名前で公開する
@_cdecl("swift_square")
func swiftSquare(_ x: Int32) -> Int32 { x * x }

let a = Vec2(x: 3, y: 4)
let b = Vec2(x: 5, y: 6)
print("dot = \(c_dot(a, b))")                    // 3*5 + 4*6 = 39
print("mul64 = \(c_mul64(100_000, 100_000))")    // 10000000000
print("callback = \(c_call_back(7))")            // 7*7 + 1 = 50
c_print_hex(0xCAFE_F00D)
