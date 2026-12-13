/* What steam_api(64).dll does first: load Steam's steamclient by full path, then CreateInterface. */
#include <windows.h>
#include <stdio.h>

#ifdef _WIN64
#define SC "steamclient64.dll"
typedef int (*pipe_fn)(void *);
#else
#define SC "steamclient.dll"
typedef int (__thiscall *pipe_fn)(void *);
#endif

int main(int argc, char **argv)
{
    const char *path = argc > 1 ? argv[1] : "C:\\Program Files (x86)\\Steam\\" SC;
    HMODULE sc = LoadLibraryExA(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    HMODULE ls = GetModuleHandleA("lsteamclient.dll");
    unsigned char *ci;
    void *iface;
    int rc = -1, pipe = 0;
    char where[MAX_PATH] = "";

    printf("%s loaded at %p (err %lu)\n", SC, sc, GetLastError());
    if (!sc) return 2;
    if (ls) GetModuleFileNameA(ls, where, sizeof(where));
    printf("lsteamclient.dll %p %s\n", ls, where);
    printf("tier0 loaded: %s\n", GetModuleHandleA(sizeof(void *) == 8 ? "tier0_s64.dll" : "tier0_s.dll") ? "yes" : "no");
    printf("header ImageBase %#llx\n", (unsigned long long)((IMAGE_NT_HEADERS *)((char *)sc + ((IMAGE_DOS_HEADER *)sc)->e_lfanew))->OptionalHeader.ImageBase);
    ci = (unsigned char *)GetProcAddress(sc, "CreateInterface");
    printf("CreateInterface %p: %02x %02x %02x ... lsteamclient's is %p\n", ci, ci[0], ci[1], ci[2],
           ls ? (void *)GetProcAddress(ls, "CreateInterface") : NULL);
    iface = ((void *(__cdecl *)(const char *, int *))ci)("SteamClient020", &rc);
    printf("CreateInterface(SteamClient020) -> %p rc %d\n", iface, rc);
    if (iface)
    {
        pipe = ((pipe_fn *)*(void **)iface)[0](iface);
        printf("ISteamClient020::CreateSteamPipe -> %#x\n", pipe);
    }
    printf("%s\n", pipe == 0x4242 ? "PASS: reached the native steamclient and back" : "FAIL");
    {
        /* steam.exe does not pass the game's stdout on */
        FILE *f = fopen(sizeof(void *) == 8 ? "C:\\sc_result64.txt" : "C:\\sc_result32.txt", "w");
        if (f) { fprintf(f, "%s pipe=%#x lsteamclient=%s\n", pipe == 0x4242 ? "PASS" : "FAIL", pipe, where); fclose(f); }
    }
    return pipe == 0x4242 ? 0 : 1;
}
