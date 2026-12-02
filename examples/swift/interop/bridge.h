// Swift から見える C の宣言 (ブリッジングヘッダ)。
// swiftc に -import-bridging-header で渡すと、Swift コンパイラに内蔵された
// clang がこのヘッダを Cpu0 向けとして解釈し、Swift から呼べるようにする。
#ifndef BRIDGE_H
#define BRIDGE_H

struct Vec2 {
  int x;
  int y;
};

// C で実装し、Swift から呼ぶ関数
int c_dot(struct Vec2 a, struct Vec2 b);
long long c_mul64(long long a, long long b);
void c_print_hex(unsigned int value);

// Swift で実装し (@_cdecl)、C から呼ぶ関数
int swift_square(int x);

// C 側のテスト (中で swift_square を呼ぶ)
int c_call_back(int x);

#endif
