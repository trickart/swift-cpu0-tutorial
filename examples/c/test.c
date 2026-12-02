// バックエンドの動作確認用。C の主な機能を一通り使い、
// 期待値と比較して結果を表示する。全て OK なら終了コード 0。
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;

#define CHECK(name, expr)                                                      \
  do {                                                                         \
    if (expr) {                                                                \
      printf("ok   %s\n", name);                                               \
    } else {                                                                   \
      printf("FAIL %s\n", name);                                               \
      failures++;                                                              \
    }                                                                          \
  } while (0)

// 最適化で定数に畳み込まれないよう、volatile 経由で値を渡す
static volatile int vi;
static int opaque(int x) {
  vi = x;
  return vi;
}

// --- 再帰 -------------------------------------------------------------------
static int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

// --- 引数が多い関数 (3 個目以降はスタック渡し) -----------------------------
static __attribute__((noinline)) int sum6(int a, int b, int c, int d, int e,
                                          int f) {
  return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f;
}

// --- 可変長引数 -------------------------------------------------------------
static int vsum(int n, ...) {
  va_list ap;
  va_start(ap, n);
  int s = 0;
  for (int i = 0; i < n; i++)
    s += va_arg(ap, int);
  long long tail = va_arg(ap, long long);
  va_end(ap);
  return s + (int)(tail >> 32) + (int)tail;
}

// --- 構造体の値渡し・値返し -------------------------------------------------
struct Vec {
  int x, y, z;
  long long w;
};
static __attribute__((noinline)) struct Vec make_vec(int a) {
  struct Vec v = {a, a + 1, a + 2, 1000000000000LL + a};
  return v;
}
static __attribute__((noinline)) long long vec_sum(struct Vec v) {
  return v.x + v.y + v.z + v.w;
}

// --- 関数ポインタ / switch --------------------------------------------------
static int twice(int x) { return x * 2; }
static int square(int x) { return x * x; }
static __attribute__((noinline)) int apply(int (*f)(int), int x) { return f(x); }

static __attribute__((noinline)) int classify(int x) {
  switch (x) {
  case 0: return 10;
  case 1: return 11;
  case 2: return 22;
  case 3: return 33;
  case 4: return 44;
  case 5: return 55;
  case 6: return 66;
  default: return -1;
  }
}

// --- グローバル変数 ---------------------------------------------------------
static int table[8] = {3, 1, 4, 1, 5, 9, 2, 6};
static int zeroed[4];
static const char *names[] = {"zero", "one", "two"};

// --- 大きなスタックフレーム (オフセットが 16 ビットを超える) ----------------
static __attribute__((noinline)) int big_frame(int seed) {
  volatile int big[20000];
  for (int i = 0; i < 20000; i++)
    big[i] = seed + i;
  return big[0] + big[19999];
}

int main(void) {
  // 整数演算
  int a = opaque(100), b = opaque(7), n = opaque(-100);
  CHECK("add/sub", a + b == 107 && a - b == 93);
  CHECK("mul", a * b == 700 && n * b == -700);
  CHECK("div", a / b == 14 && n / b == -14);
  CHECK("rem", a % b == 2 && n % b == -2);
  CHECK("udiv", (unsigned)n / 7u == 613566742u);
  CHECK("shift", (a << 3) == 800 && (n >> 2) == -25 &&
                     ((unsigned)n >> 28) == 15);
  CHECK("logic", (a & b) == 4 && (a | b) == 103 && (a ^ b) == 99 && ~a == -101);
  CHECK("compare", a > b && !(a < b) && n < b && (unsigned)n > (unsigned)b &&
                       a >= 100 && a <= 100 && a != b);
  CHECK("const32", opaque(0x12345678) + 1 == 0x12345679);

  // 64 ビット整数 (2 つのレジスタに分割される)
  long long x = 0x100000000LL + opaque(5), y = opaque(3);
  CHECK("add64", x + y == 0x100000008LL);
  CHECK("sub64", y - x == -0x100000002LL);
  CHECK("mul64", x * y == 0x30000000fLL);
  CHECK("div64", x / y == 0x55555557LL && x % y == 0);
  CHECK("shift64", (x << opaque(4)) == 0x1000000050LL &&
                       (x >> opaque(31)) == 2);
  CHECK("cmp64", x > y && -x < y);

  // 浮動小数点 (全て compiler-rt のソフトウェア実装)
  double d = opaque(3) / 2.0;
  float f = (float)opaque(10) / 4;
  CHECK("double", d == 1.5 && d * 4 == 6.0 && d + 0.25 == 1.75);
  CHECK("float", f == 2.5f && (int)(f * 2) == 5);
  CHECK("fp conv", (int)(d * 1000) == 1500 && (double)f == 2.5);

  // 関数呼び出し
  CHECK("recursion", fib(15) == 610);
  CHECK("stack args", sum6(1, 2, 3, 4, 5, 6) == 91);
  CHECK("varargs", vsum(3, 10, 20, 30, 0x500000007LL) == 72);
  struct Vec v = make_vec(opaque(1));
  CHECK("struct return", v.x == 1 && v.y == 2 && v.z == 3);
  CHECK("struct byval", vec_sum(v) == 1000000000007LL);
  CHECK("func ptr", apply(twice, 21) == 42 && apply(square, 9) == 81);
  CHECK("switch", classify(opaque(4)) == 44 && classify(opaque(9)) == -1);

  // メモリ
  int total = 0;
  for (int i = 0; i < 8; i++)
    total += table[i];
  CHECK("global array", total == 31 && zeroed[2] == 0);
  CHECK("string", strlen(names[2]) == 3 && strcmp(names[1], "one") == 0);
  char buf[16];
  memset(buf, 'x', sizeof buf);
  memcpy(buf, "hello", 6);
  CHECK("memcpy", strcmp(buf, "hello") == 0 && buf[7] == 'x');
  signed char sc = (signed char)opaque(200);
  unsigned short us = (unsigned short)opaque(70000);
  CHECK("narrow", sc == -56 && us == 4464);
  CHECK("big frame", big_frame(opaque(1)) == 20001);

  // ヒープ
  int *p = malloc(100 * sizeof(int));
  int *q = malloc(50 * sizeof(int));
  for (int i = 0; i < 100; i++)
    p[i] = i;
  free(q);
  int *r = malloc(10 * sizeof(int));
  CHECK("malloc", p && q && r == q && p[99] == 99);
  free(p);
  free(r);

  // printf
  printf("printf: %d %u %x %s %c %05d %lld\n", -42, 42u, 0xbeef, "str", '!', 42,
         -1234567890123LL);

  printf("%s (%d failures)\n", failures ? "FAILED" : "ALL PASSED", failures);
  return failures;
}
