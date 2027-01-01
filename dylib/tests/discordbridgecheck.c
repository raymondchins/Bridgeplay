#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/select.h>
#include <sys/time.h>
#include <unistd.h>
#include <wchar.h>

typedef void *HANDLE;
typedef uint32_t DWORD;
typedef int BOOL;
typedef void *LPVOID;
typedef intptr_t LPARAM;
typedef wchar_t WCHAR;
typedef int SOCKET;
typedef long NTSTATUS;
typedef int PROCESSINFOCLASS;
typedef DWORD (*LPTHREAD_START_ROUTINE)(LPVOID);

#define TRUE 1
#define FALSE 0
#define WINAPI
#define INFINITE 0xffffffffu
#define INVALID_HANDLE_VALUE ((HANDLE)(intptr_t)-1)
#define INVALID_SOCKET ((SOCKET)(intptr_t)-1)
#define PIPE_ACCESS_DUPLEX 3
#define PIPE_TYPE_BYTE 0
#define PIPE_READMODE_BYTE 0
#define PIPE_WAIT 0
#define PIPE_UNLIMITED_INSTANCES 255
#define ERROR_PIPE_CONNECTED 535
#define AF_INET 2
#define SOCK_STREAM 1
#define IPPROTO_TCP 6
#define TH32CS_SNAPPROCESS 2
#define MAKEWORD(a, b) ((uint16_t)(((a) & 0xff) | (((b) & 0xff) << 8)))
#define _stricmp strcasecmp

struct sockaddr {
    int family;
};

struct sockaddr_in {
    unsigned short sin_family;
    unsigned short sin_port;
    struct {
        unsigned long s_addr;
    } sin_addr;
};

typedef struct WSADATA {
    int unused;
} WSADATA;

typedef struct PROCESSENTRY32 {
    DWORD dwSize;
    DWORD th32ProcessID;
    char szExeFile[260];
} PROCESSENTRY32;

HANDLE CreateNamedPipeW(const WCHAR *, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, void *);
BOOL ConnectNamedPipe(HANDLE, void *);
DWORD GetLastError(void);
BOOL CloseHandle(HANDLE);
HANDLE CreateThread(void *, size_t, LPTHREAD_START_ROUTINE, LPVOID, DWORD, DWORD *);
void Sleep(DWORD);
HANDLE CreateToolhelp32Snapshot(DWORD, DWORD);
BOOL Process32First(HANDLE, PROCESSENTRY32 *);
BOOL Process32Next(HANDLE, PROCESSENTRY32 *);
DWORD GetCurrentProcessId(void);
HANDLE GetCurrentProcess(void);
NTSTATUS NtSetInformationProcess(HANDLE, PROCESSINFOCLASS, void *, unsigned long);
DWORD WaitForSingleObject(HANDLE, DWORD);
SOCKET socket(int, int, int);
int connect(SOCKET, const struct sockaddr *, unsigned int);
int closesocket(SOCKET);
int send(SOCKET, const char *, int, int);
int recv(SOCKET, char *, int, int);
BOOL WriteFile(HANDLE, const void *, DWORD, DWORD *, void *);
BOOL PeekNamedPipe(HANDLE, void *, DWORD, DWORD *, DWORD *, void *);
BOOL ReadFile(HANDLE, void *, DWORD, DWORD *, void *);
int WSAStartup(uint16_t, WSADATA *);
unsigned short htons(unsigned short);
unsigned long htonl(unsigned long);

#define BRIDGE_TEST
#define main bridge_main
#include "../../discord-bridge/bridge.c"
#undef main

static int snapshot_error_all;
static int snapshot_first_fails;
static const char *snapshot_plan;
static int steam_from_snapshot = 1;
static int snapshot_calls;
static int sleep_calls;
static int conversion_calls;
static int conversion_saw_steam;
static int snapshots_steam;
static long nt_status;
static HANDLE nt_event;
static int wait_calls;
static HANDLE waited_handle;

#define MAX_PROCS 4
static char snapshot_names[MAX_PROCS][32];
static int snapshot_count;
static int snapshot_pos;

HANDLE CreateNamedPipeW(const WCHAR *name, DWORD access, DWORD mode, DWORD instances,
                        DWORD in_size, DWORD out_size, DWORD timeout, void *security)
{
    (void)name; (void)access; (void)mode; (void)instances;
    (void)in_size; (void)out_size; (void)timeout; (void)security;
    return (HANDLE)(intptr_t)1;
}

BOOL ConnectNamedPipe(HANDLE pipe, void *overlapped)
{
    (void)pipe; (void)overlapped;
    return TRUE;
}

DWORD GetLastError(void)
{
    return 0;
}

BOOL CloseHandle(HANDLE handle)
{
    (void)handle;
    return TRUE;
}

HANDLE CreateThread(void *attrs, size_t stack, LPTHREAD_START_ROUTINE start,
                    LPVOID param, DWORD flags, DWORD *id)
{
    (void)attrs; (void)stack; (void)start; (void)param; (void)flags; (void)id;
    return (HANDLE)(intptr_t)1;
}

void Sleep(DWORD ms)
{
    (void)ms;
    ++sleep_calls;
}

HANDLE CreateToolhelp32Snapshot(DWORD flags, DWORD pid)
{
    (void)pid;
    (void)flags;
    ++snapshot_calls;
    snapshots_steam = 0;
    int failing = snapshot_error_all;
    char mode = 0;
    if (snapshot_plan && (size_t)snapshot_calls <= strlen(snapshot_plan)) {
        mode = snapshot_plan[snapshot_calls - 1];
        if (mode == 'F') failing = 1;
    }
    if (failing) return INVALID_HANDLE_VALUE;
    snapshot_count = 1;
    strcpy(snapshot_names[0], "bridge.exe");
    if ((mode == 'S') || (!mode && snapshot_calls >= steam_from_snapshot)) {
        strcpy(snapshot_names[1], "steam.exe");
        snapshot_count = 2;
    }
    return (HANDLE)(intptr_t)1;
}

static BOOL fill_entry(PROCESSENTRY32 *entry, int pos)
{
    if (pos >= snapshot_count) return FALSE;
    memset(entry, 0, sizeof(*entry));
    entry->dwSize = sizeof(*entry);
    strncpy(entry->szExeFile, snapshot_names[pos], sizeof(entry->szExeFile) - 1);
    if (strcmp(snapshot_names[pos], "steam.exe") == 0) {
        entry->th32ProcessID = 100;
        snapshots_steam = 1;
    } else {
        entry->th32ProcessID = 42;
    }
    return TRUE;
}

BOOL Process32First(HANDLE snapshot, PROCESSENTRY32 *entry)
{
    (void)snapshot;
    if (snapshot_first_fails) return FALSE;
    snapshot_pos = 0;
    return fill_entry(entry, snapshot_pos++);
}

BOOL Process32Next(HANDLE snapshot, PROCESSENTRY32 *entry)
{
    (void)snapshot;
    return fill_entry(entry, snapshot_pos++);
}

DWORD GetCurrentProcessId(void)
{
    return 42;
}

HANDLE GetCurrentProcess(void)
{
    return (HANDLE)(intptr_t)42;
}

NTSTATUS NtSetInformationProcess(HANDLE process, PROCESSINFOCLASS cls, void *info,
                                 unsigned long size)
{
    (void)process; (void)cls; (void)size;
    ++conversion_calls;
    conversion_saw_steam = snapshots_steam;
    if (nt_status != 0) return nt_status;
    *(HANDLE *)info = nt_event;
    return 0;
}

DWORD WaitForSingleObject(HANDLE handle, DWORD ms)
{
    (void)ms;
    ++wait_calls;
    waited_handle = handle;
    return 0;
}

SOCKET socket(int domain, int type, int protocol)
{
    (void)domain; (void)type; (void)protocol;
    return 0;
}

int connect(SOCKET s, const struct sockaddr *addr, unsigned int len)
{
    (void)s; (void)addr; (void)len;
    return -1;
}

int closesocket(SOCKET s)
{
    (void)s;
    return 0;
}

int send(SOCKET s, const char *buf, int len, int flags)
{
    (void)s; (void)buf; (void)len; (void)flags;
    return -1;
}

int recv(SOCKET s, char *buf, int len, int flags)
{
    (void)s; (void)buf; (void)len; (void)flags;
    return -1;
}

int select(int nfds, fd_set *read, fd_set *write, fd_set *except, struct timeval *timeout)
{
    (void)nfds; (void)read; (void)write; (void)except; (void)timeout;
    return 0;
}

BOOL WriteFile(HANDLE file, const void *buf, DWORD count, DWORD *written, void *overlapped)
{
    (void)file; (void)buf; (void)count; (void)overlapped;
    if (written) *written = count;
    return TRUE;
}

BOOL PeekNamedPipe(HANDLE pipe, void *buf, DWORD size, DWORD *read, DWORD *available,
                   void *overlapped)
{
    (void)pipe; (void)buf; (void)size; (void)read; (void)overlapped;
    if (available) *available = 0;
    return TRUE;
}

BOOL ReadFile(HANDLE file, void *buf, DWORD count, DWORD *read, void *overlapped)
{
    (void)file; (void)buf; (void)count; (void)overlapped;
    if (read) *read = 0;
    return TRUE;
}

int WSAStartup(uint16_t version, WSADATA *data)
{
    (void)version; (void)data;
    return 0;
}

unsigned short htons(unsigned short value)
{
    return value;
}

unsigned long htonl(unsigned long value)
{
    return value;
}

static int failures;

static void check(int condition, const char *name)
{
    if (condition) {
        printf("  ok    %s\n", name);
    } else {
        printf("  FAIL  %s\n", name);
        ++failures;
    }
}

static void reset(void)
{
    snapshot_error_all = 0;
    snapshot_first_fails = 0;
    snapshot_plan = NULL;
    steam_from_snapshot = 1;
    snapshot_calls = 0;
    sleep_calls = 0;
    conversion_calls = 0;
    conversion_saw_steam = 0;
    snapshots_steam = 0;
    nt_status = 0;
    nt_event = (HANDLE)(intptr_t)0x1234;
    wait_calls = 0;
    waited_handle = NULL;
    snapshot_count = 0;
    snapshot_pos = 0;
}

static int run_main(char *log, size_t cap)
{
    char *argv[] = { "discord-bridge.exe", "1234", NULL };
    int fds[2];
    fflush(stderr);
    assert(pipe(fds) == 0);
    int saved = dup(2);
    assert(saved >= 0);
    assert(dup2(fds[1], 2) == 2);
    close(fds[1]);
    int rc = bridge_main(2, argv);
    fflush(stderr);
    assert(dup2(saved, 2) == 2);
    close(saved);
    ssize_t n = read(fds[0], log, cap - 1);
    close(fds[0]);
    log[n > 0 ? n : 0] = '\0';
    return rc;
}

int main(void)
{
    setenv("BRIDGEPLAY_DISCORD_TOKEN", "0123456789abcdef0123456789abcdef", 1);

    reset();
    steam_from_snapshot = 999;
    check(steam_process_exists() == 0, "steam.exe absence is reported as zero");
    reset();
    snapshot_first_fails = 1;
    check(steam_process_exists() == -1, "a failed process enumeration is reported");

    reset();
    steam_from_snapshot = 30;
    HANDLE event = become_system_process();
    check(event == nt_event && snapshot_calls == 30 && sleep_calls == 29 &&
          conversion_calls == 1 && conversion_saw_steam,
          "waits for steam.exe before becoming a system process");

    reset();
    snapshot_error_all = 1;
    event = become_system_process();
    check(event == nt_event && snapshot_calls == 20 && sleep_calls == 19 &&
          conversion_calls == 1 && !conversion_saw_steam,
          "converts after process enumeration fails");

    reset();
    snapshot_plan = "FFFFFFFFFFFFFFFFFFF" "N" "FFFFFFFFFFFFFFFFFFF" "S";
    event = become_system_process();
    check(event == nt_event && snapshot_calls == 40 && sleep_calls == 39 &&
          conversion_calls == 1 && conversion_saw_steam,
          "a successful enumeration resets the failure count");

    reset();
    nt_status = 0xC0000002L;
    char log[4096];
    int rc = run_main(log, sizeof(log));
    check(rc == 1 && conversion_calls == 1 && strstr(log, "could not become a system process"),
          "a refused conversion logs and exits 1");

    reset();
    nt_event = NULL;
    rc = run_main(log, sizeof(log));
    check(rc == 1 && strstr(log, "could not become a system process"),
          "a missing shutdown handle logs and exits 1");

    reset();
    event = (HANDLE)(intptr_t)0x5678;
    nt_event = event;
    rc = run_main(log, sizeof(log));
    check(rc == 0 && wait_calls == 1 && waited_handle == event,
          "the bridge waits on the shutdown handle and exits 0");
    check(strstr(log, "could not become") == NULL, "successful startup has no conversion error");

    if (failures) {
        printf("==> discordbridgecheck: %d failure(s)\n", failures);
        return 1;
    }
    printf("==> discordbridgecheck: bridge lifecycle checks passed\n");
    return 0;
}
