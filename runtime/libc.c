/* libc.c - Cpu0 シミュレータ用の最小限の C ライブラリ
 *
 * C のサンプルと Embedded Swift のランタイムが必要とする関数だけを実装する。
 *
 *   Embedded Swift が要求するもの:
 *     posix_memalign / free   ... クラスのインスタンスなどのヒープ確保
 *     putchar                 ... print()
 *     memcpy / memmove / memset ... 値のコピー (LLVM が呼び出しを生成する)
 *     arc4random_buf          ... Dictionary / Set のハッシュの種
 */

#include <cpu0.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- 入出力 ------------------------------------------------------------ */

int putchar(int c) {
  CPU0_IO_PUTCHAR = (unsigned char)c;
  return c;
}

int getchar(void) { return (int)CPU0_IO_GETCHAR; }

int puts(const char *s) {
  while (*s)
    putchar(*s++);
  putchar('\n');
  return 0;
}

_Noreturn void exit(int status) {
  /* cpu0sim はここで終了コードつきで止まる。Verilog 実装ではこの書き込みは
   * 無視されるので、続く __cpu0_halt() で止める。 */
  CPU0_IO_EXIT = (unsigned int)status;
  __cpu0_halt(status);
}

_Noreturn void abort(void) {
  puts("abort() called");
  exit(134);
}

/* ---- メモリ操作 -------------------------------------------------------- */
/* コンパイラがこれらのループ自体を memcpy などの呼び出しに置き換えて
 * 無限再帰になるのを防ぐため、Makefile で -fno-builtin を付けている。 */

void *memcpy(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  while (n--)
    *d++ = *s++;
  return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  if (d < s) {
    while (n--)
      *d++ = *s++;
  } else {
    /* 領域が重なっていても壊れないよう後ろからコピーする */
    d += n;
    s += n;
    while (n--)
      *--d = *--s;
  }
  return dst;
}

void *memset(void *dst, int c, size_t n) {
  unsigned char *d = dst;
  while (n--)
    *d++ = (unsigned char)c;
  return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
  const unsigned char *x = a, *y = b;
  for (; n--; x++, y++)
    if (*x != *y)
      return *x - *y;
  return 0;
}

size_t strlen(const char *s) {
  size_t n = 0;
  while (s[n])
    n++;
  return n;
}

int strcmp(const char *a, const char *b) {
  while (*a && *a == *b)
    a++, b++;
  return (unsigned char)*a - (unsigned char)*b;
}

/* ---- ヒープ ------------------------------------------------------------ */
/* K&R の malloc と同じ「アドレス順のフリーリスト + first fit」方式。
 *
 *   ブロック:  | size | next | ... 本体 ... |
 *                             ^ 利用者に返すポインタの直前のワードには、
 *                               ブロック先頭へのポインタを書いておく。
 *                               (アラインメント調整で本体の位置がずれても
 *                                free() がブロックを見つけられるようにする)
 */

typedef struct Block {
  size_t size;        /* ヘッダを含むブロック全体のバイト数 */
  struct Block *next; /* 次の空きブロック (空きのときだけ有効) */
} Block;

/* リンカスクリプトが定義するヒープの範囲 */
extern char __heap_start[], __heap_end[];

static Block *free_list;
static char *heap_brk; /* まだ一度も使っていない領域の先頭 */

#define ALIGN_UP(x, a) (((x) + ((a) - 1)) & ~((size_t)(a) - 1))

static Block *take_block(size_t need) {
  /* 1. フリーリストから十分な大きさのブロックを探す */
  for (Block **link = &free_list; *link; link = &(*link)->next) {
    Block *b = *link;
    if (b->size < need)
      continue;
    if (b->size - need >= 32) {
      /* 余りが十分大きければ分割して、後半を空きとして残す */
      Block *rest = (Block *)((char *)b + need);
      rest->size = b->size - need;
      rest->next = b->next;
      b->size = need;
      *link = rest;
    } else {
      *link = b->next;
    }
    return b;
  }

  /* 2. 無ければ未使用領域から切り出す */
  if (!heap_brk)
    heap_brk = __heap_start;
  if ((size_t)(__heap_end - heap_brk) < need)
    return NULL;
  Block *b = (Block *)heap_brk;
  heap_brk += need;
  b->size = need;
  return b;
}

int posix_memalign(void **memptr, size_t alignment, size_t size) {
  if (alignment < 8)
    alignment = 8;
  /* ヘッダ + 戻り先ポインタ + アラインメント調整分 + 本体 */
  size_t need = ALIGN_UP(sizeof(Block) + sizeof(void *) + alignment + size, 8);
  Block *b = take_block(need);
  if (!b)
    return 12; /* ENOMEM */

  uintptr_t user =
      ALIGN_UP((uintptr_t)b + sizeof(Block) + sizeof(void *), alignment);
  ((Block **)user)[-1] = b;
  *memptr = (void *)user;
  return 0;
}

void *malloc(size_t size) {
  void *p;
  return posix_memalign(&p, 8, size) == 0 ? p : NULL;
}

void free(void *ptr) {
  if (!ptr)
    return;
  Block *b = ((Block **)ptr)[-1];

  /* アドレス順を保つ位置に挿入する */
  Block **link = &free_list;
  while (*link && *link < b)
    link = &(*link)->next;
  b->next = *link;
  *link = b;

  /* 後ろの空きブロックと隣接していれば結合する */
  if (b->next && (char *)b + b->size == (char *)b->next) {
    b->size += b->next->size;
    b->next = b->next->next;
  }
  /* 前の空きブロックと隣接していれば結合する */
  if (link != &free_list) {
    Block *prev = (Block *)((char *)link - offsetof(Block, next));
    if ((char *)prev + prev->size == (char *)b) {
      prev->size += b->size;
      prev->next = b->next;
    }
  }
}

void *calloc(size_t count, size_t size) {
  size_t total = count * size;
  void *p = malloc(total);
  if (p)
    memset(p, 0, total);
  return p;
}

void *realloc(void *ptr, size_t size) {
  if (!ptr)
    return malloc(size);
  Block *b = ((Block **)ptr)[-1];
  size_t old = (size_t)((char *)b + b->size - (char *)ptr);
  if (size <= old)
    return ptr;
  void *p = malloc(size);
  if (p) {
    memcpy(p, ptr, old);
    free(ptr);
  }
  return p;
}

/* ---- 乱数 -------------------------------------------------------------- */
/* 本物の乱数源は無いので、固定の種から始まる xorshift で代用する。
 * (毎回同じ結果になるので、デバッグにはむしろ都合がよい) */

void arc4random_buf(void *buf, size_t nbytes) {
  static uint32_t state = 0x12345678;
  unsigned char *p = buf;
  while (nbytes--) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    *p++ = (unsigned char)state;
  }
}

/* ---- 数学関数 ---------------------------------------------------------- */
/* Swift の標準ライブラリが使うもの (Dictionary の容量計算が ceil を呼ぶ)
 * だけを用意する。浮動小数点演算そのものは compiler-rt が担当する。 */

double fabs(double x) { return x < 0 ? -x : x; }

double trunc(double x) {
  /* 2^52 以上の double は既に整数値。NaN もこの条件で素通しになる。 */
  if (!(fabs(x) < 4503599627370496.0))
    return x;
  return (double)(long long)x;
}

double floor(double x) {
  double t = trunc(x);
  return t > x ? t - 1.0 : t;
}

double ceil(double x) {
  double t = trunc(x);
  return t < x ? t + 1.0 : t;
}

float fabsf(float x) { return x < 0 ? -x : x; }

float truncf(float x) {
  /* 2^23 以上の float は既に整数値 */
  if (!(fabsf(x) < 8388608.0f))
    return x;
  return (float)(int)x;
}

float floorf(float x) {
  float t = truncf(x);
  return t > x ? t - 1.0f : t;
}

float ceilf(float x) {
  float t = truncf(x);
  return t < x ? t + 1.0f : t;
}

/* ---- スタック保護 ------------------------------------------------------ */

uintptr_t __stack_chk_guard = 0xdeadbeef;

_Noreturn void __stack_chk_fail(void) {
  puts("stack smashing detected");
  exit(134);
}

/* ---- printf ------------------------------------------------------------ */
/* 対応する書式: %d %i %u %x %c %s %p %%、長さ修飾子 l / ll、
 * フラグ 0、最小幅。浮動小数点には対応しない。 */

static int print_unsigned(unsigned long long value, unsigned base, int width,
                          char pad, int negative) {
  char buf[24];
  int len = 0;
  do {
    unsigned digit = (unsigned)(value % base);
    buf[len++] = (char)(digit < 10 ? '0' + digit : 'a' + digit - 10);
    value /= base;
  } while (value);

  int count = 0;
  if (negative && pad == '0') {
    putchar('-');
    count++;
  }
  for (int i = len + negative; i < width; i++) {
    putchar(pad);
    count++;
  }
  if (negative && pad != '0') {
    putchar('-');
    count++;
  }
  while (len) {
    putchar(buf[--len]);
    count++;
  }
  return count;
}

int vprintf(const char *fmt, va_list ap) {
  int count = 0;
  for (; *fmt; fmt++) {
    if (*fmt != '%') {
      putchar(*fmt);
      count++;
      continue;
    }
    fmt++;

    char pad = ' ';
    int width = 0, longs = 0;
    if (*fmt == '0') {
      pad = '0';
      fmt++;
    }
    while (*fmt >= '0' && *fmt <= '9')
      width = width * 10 + (*fmt++ - '0');
    while (*fmt == 'l') {
      longs++;
      fmt++;
    }

    switch (*fmt) {
    case 'd':
    case 'i': {
      long long v = longs >= 2 ? va_arg(ap, long long) : va_arg(ap, int);
      unsigned long long u = v < 0 ? -(unsigned long long)v : (unsigned long long)v;
      count += print_unsigned(u, 10, width, pad, v < 0);
      break;
    }
    case 'u':
    case 'x': {
      unsigned long long v =
          longs >= 2 ? va_arg(ap, unsigned long long) : va_arg(ap, unsigned);
      count += print_unsigned(v, *fmt == 'x' ? 16 : 10, width, pad, 0);
      break;
    }
    case 'p':
      putchar('0');
      putchar('x');
      count += 2 + print_unsigned((uintptr_t)va_arg(ap, void *), 16, 8, '0', 0);
      break;
    case 'c':
      putchar(va_arg(ap, int));
      count++;
      break;
    case 's': {
      const char *s = va_arg(ap, const char *);
      if (!s)
        s = "(null)";
      for (; *s; s++) {
        putchar(*s);
        count++;
      }
      break;
    }
    case '%':
      putchar('%');
      count++;
      break;
    case '\0':
      return count;
    default:
      putchar('%');
      putchar(*fmt);
      count += 2;
      break;
    }
  }
  return count;
}

int printf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  int count = vprintf(fmt, ap);
  va_end(ap);
  return count;
}
