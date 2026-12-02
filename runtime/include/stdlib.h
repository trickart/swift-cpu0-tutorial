#ifndef _STDLIB_H
#define _STDLIB_H
#include <stddef.h>
void *malloc(size_t size);
void *calloc(size_t count, size_t size);
void *realloc(void *ptr, size_t size);
void free(void *ptr);
int posix_memalign(void **memptr, size_t alignment, size_t size);
_Noreturn void abort(void);
_Noreturn void exit(int status);
void arc4random_buf(void *buf, size_t nbytes);
#endif
