// Swift から呼ばれる C の関数。
#include "bridge.h"
#include <stdio.h>

int c_dot(struct Vec2 a, struct Vec2 b) { return a.x * b.x + a.y * b.y; }

long long c_mul64(long long a, long long b) { return a * b; }

void c_print_hex(unsigned int value) { printf("0x%08x\n", value); }

int c_call_back(int x) { return swift_square(x) + 1; }
