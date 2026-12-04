/* SPDX-License-Identifier: GPL-3.0-only */
#include <assert.h>
#define __declspec(x)
#define __stdcall
#include "hwgl.c"

PROC real_fns[1];
const char *const export_names[1];
const unsigned export_count = 0;
HANDLE LoadLibraryA(const char *name) { (void)name; return 0; }
PROC GetProcAddress(HANDLE module, const char *name) { (void)module; (void)name; return 0; }
unsigned GetSystemDirectoryA(char *buf, unsigned size) { (void)buf; (void)size; return 0; }
void OutputDebugStringA(const char *msg) { (void)msg; }
HANDLE GetProcessHeap(void) { assert(0); return 0; }
void *HeapAlloc(HANDLE heap, unsigned flags, unsigned size) { (void)heap; (void)flags; (void)size; assert(0); return 0; }
int HeapFree(HANDLE heap, unsigned flags, void *ptr) { (void)heap; (void)flags; (void)ptr; assert(0); return 0; }
void AcquireSRWLockExclusive(void **lock) { (void)lock; assert(0); }
void ReleaseSRWLockExclusive(void **lock) { (void)lock; assert(0); }

static HANDLE check_attributes(HANDLE dc, HANDLE share, const int *attrs)
{
    (void)share;
    assert(attrs[0] == WGL_CONTEXT_MAJOR_VERSION_ARB && attrs[1] == 3);
    assert(attrs[2] == WGL_CONTEXT_MINOR_VERSION_ARB && attrs[3] == 2);
    assert(attrs[4] == WGL_CONTEXT_FLAGS_ARB && attrs[5] == WGL_CONTEXT_FORWARD_COMPATIBLE_BIT_ARB);
    assert(attrs[6] == WGL_CONTEXT_PROFILE_MASK_ARB && attrs[7] == WGL_CONTEXT_CORE_PROFILE_BIT_ARB);
    for (int i = 0; i < MAX_ATTRIB_PAIRS - 1; i++) {
        assert(attrs[8 + 2 * i] == 0x2093);
        assert(attrs[9 + 2 * i] == i);
    }
    assert(attrs[8 + 2 * (MAX_ATTRIB_PAIRS - 1)] == 0);
    return dc;
}

int main(void)
{
    int attrs[MAX_ATTRIB_PAIRS * 2 + 1] = { WGL_CONTEXT_MAJOR_VERSION_ARB, 3 };
    for (int i = 0; i < MAX_ATTRIB_PAIRS - 1; i++) {
        attrs[2 + 2 * i] = 0x2093;
        attrs[3 + 2 * i] = i;
    }

    real_wglCreateContextAttribsARB = check_attributes;
    assert(hw_wglCreateContextAttribsARB(attrs, 0, attrs) == attrs);
    return 0;
}
