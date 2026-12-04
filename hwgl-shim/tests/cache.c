#include <assert.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#define __declspec(x)
#define __stdcall
#include "../hwgl.c"

PROC real_fns[1];
const char *const export_names[1] = { 0 };
const unsigned export_count = 0;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local HANDLE current;
static int generation;
static char long_extension[40001];
HANDLE LoadLibraryA(const char *n) { (void)n; return 0; }
PROC GetProcAddress(HANDLE h, const char *n) { (void)h; (void)n; return 0; }
unsigned GetSystemDirectoryA(char *b, unsigned n) { (void)b; (void)n; return 0; }
void OutputDebugStringA(const char *s) { (void)s; }
HANDLE GetProcessHeap(void) { return (HANDLE)1; }
void *HeapAlloc(HANDLE h, unsigned f, unsigned n) { (void)h; (void)f; return malloc(n); }
int HeapFree(HANDLE h, unsigned f, void *p) { (void)h; (void)f; free(p); return 1; }
void AcquireSRWLockExclusive(void **p) { (void)p; pthread_mutex_lock(&mutex); }
void ReleaseSRWLockExclusive(void **p) { (void)p; pthread_mutex_unlock(&mutex); }
static HANDLE get_current(void) { return current; }
static int delete_context(HANDLE h) { (void)h; return 1; }
static const unsigned char *get_string(unsigned n) { (void)n; return 0; }
static unsigned get_error(void) { return 0; }
static void get_integer(unsigned n, int *v) { (void)n; *v = 2; }
static const unsigned char *get_string_i(unsigned n, unsigned i) {
    (void)n;
    if (current == (HANDLE)1 && generation == 2) return (const unsigned char *)(i ? "tail" : long_extension);
    if (current == (HANDLE)1) return (const unsigned char *)(i ? "one_b" : (generation ? "new" : "one_a"));
    return (const unsigned char *)(i ? "two_b" : "two_a");
}
static PROC get_proc(const char *n) { return strcmp(n, "glGetStringi") ? 0 : (PROC)get_string_i; }
static void *query(void *ctx) {
    current = ctx;
    const char *expected = ctx == (HANDLE)1 ? "one_a one_b" : "two_a two_b";
    for (int i = 0; i < 10000; i++) assert(!strcmp((const char *)hw_glGetString(GL_EXTENSIONS), expected));
    return 0;
}
int main(void) {
    real_glGetString = get_string; real_wglGetCurrentContext = get_current;
    real_wglGetProcAddress = get_proc; real_glGetError = get_error;
    real_glGetIntegerv = get_integer; real_wglDeleteContext = delete_context;
    assert(!hw_glGetString(GL_EXTENSIONS));
    pthread_t threads[8];
    for (int i = 0; i < 8; i++) assert(!pthread_create(&threads[i], 0, query, (HANDLE)(long)(1 + i % 2)));
    for (int i = 0; i < 8; i++) assert(!pthread_join(threads[i], 0));
    assert(hw_wglDeleteContext((HANDLE)1)); generation = 1; current = (HANDLE)1;
    assert(!strcmp((const char *)hw_glGetString(GL_EXTENSIONS), "new one_b"));
    assert(hw_wglDeleteContext((HANDLE)1));
    memset(long_extension, 'x', sizeof(long_extension) - 1); generation = 2;
    const char *long_result = (const char *)hw_glGetString(GL_EXTENSIONS);
    assert(strlen(long_result) == 40005 && !strcmp(long_result + 40000, " tail"));
    assert(hw_wglDeleteContext((HANDLE)1)); assert(hw_wglDeleteContext((HANDLE)2));
    return 0;
}
