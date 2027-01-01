#ifndef BRIDGE_TEST
#include <winsock2.h>
#include <windows.h>
#include <winternl.h>
#include <tlhelp32.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* One pipe instance per client, forwarded to the Mac helper's relay:
 * the helper listens on 127.0.0.1:<port>, the bridge sends the 32-byte
 * BRIDGEPLAY_DISCORD_TOKEN and the pipe index byte, then both directions are
 * copied unchanged. */

static int g_port;
static char g_token[33];

typedef struct {
    HANDLE pipe;
    int index;
} Job;

static HANDLE create_pipe(int idx)
{
    wchar_t name[64];
    swprintf(name, 64, L"\\\\.\\pipe\\discord-ipc-%d", idx);
    return CreateNamedPipeW(name, PIPE_ACCESS_DUPLEX,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
        PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, NULL);
}

static SOCKET relay_connect(int port)
{
    for (int i = 0; i < 40; i++) {
        SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (s == INVALID_SOCKET) return INVALID_SOCKET;
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons((unsigned short)port);
        addr.sin_addr.s_addr = htonl(0x7f000001);
        if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) == 0) return s;
        closesocket(s);
        Sleep(50);
    }
    return INVALID_SOCKET;
}

static DWORD WINAPI forward_thread(LPVOID lp)
{
    Job *j = lp;
    char auth[33];
    memcpy(auth, g_token, 32);
    auth[32] = (char)j->index;
    SOCKET s = relay_connect(g_port);
    if (s == INVALID_SOCKET || send(s, auth, 33, 0) != 33) {
        fprintf(stderr, "discord-bridge: relay port %d unreachable for pipe %d\n", g_port, j->index);
        fflush(stderr);
        if (s != INVALID_SOCKET) closesocket(s);
        CloseHandle(j->pipe);
        free(j);
        return 1;
    }
    fprintf(stderr, "discord-bridge: pipe %d client connected\n", j->index);
    fflush(stderr);
    char buf[1024];
    for (;;) {
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(s, &readable);
        struct timeval wait = { 0, 20000 };
        int sel = select(0, &readable, NULL, NULL, &wait);
        if (sel > 0 && FD_ISSET(s, &readable)) {
            int n = recv(s, buf, sizeof(buf), 0);
            if (n <= 0) break;
            DWORD off = 0, w = 0;
            while (off < (DWORD)n) {
                if (!WriteFile(j->pipe, buf + off, (DWORD)n - off, &w, NULL) || w == 0) goto done;
                off += w;
            }
        }
        DWORD available = 0;
        if (!PeekNamedPipe(j->pipe, NULL, 0, NULL, &available, NULL)) break;
        if (available > 0) {
            DWORD want = available < (DWORD)sizeof(buf) ? available : (DWORD)sizeof(buf);
            DWORD read = 0;
            if (!ReadFile(j->pipe, buf, want, &read, NULL) || read == 0) break;
            DWORD off = 0;
            while (off < read) {
                int n = send(s, buf + off, (int)(read - off), 0);
                if (n <= 0) goto done;
                off += (DWORD)n;
            }
        }
    }
done:
    closesocket(s);
    CloseHandle(j->pipe);
    free(j);
    return 0;
}

static DWORD WINAPI accept_thread(LPVOID lp)
{
    int idx = (int)(intptr_t)lp;
    HANDLE h = create_pipe(idx);
    for (;;) {
        if (h == INVALID_HANDLE_VALUE) {
            Sleep(100);
            h = create_pipe(idx);
            continue;
        }
        BOOL ok = ConnectNamedPipe(h, NULL);
        DWORD err = ok ? 0 : GetLastError();
        if (!ok && err != ERROR_PIPE_CONNECTED) {
            CloseHandle(h);
            Sleep(100);
            h = create_pipe(idx);
            continue;
        }
        HANDLE next = create_pipe(idx);
        Job *j = malloc(sizeof(Job));
        j->pipe = h;
        j->index = idx;
        HANDLE th = CreateThread(NULL, 0, forward_thread, j, 0, NULL);
        if (th) CloseHandle(th);
        h = next;
    }
    return 0;
}

static int steam_process_exists(void)
{
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return -1;
    PROCESSENTRY32 entry;
    entry.dwSize = sizeof(entry);
    int found = 0;
    if (!Process32First(snapshot, &entry)) {
        CloseHandle(snapshot);
        return -1;
    }
    do {
        if (entry.th32ProcessID != GetCurrentProcessId() &&
            _stricmp(entry.szExeFile, "steam.exe") == 0) {
            found = 1;
            break;
        }
    } while (Process32Next(snapshot, &entry));
    CloseHandle(snapshot);
    return found;
}

/* A long-lived user process keeps wineserver's shutdown event from firing after the
 * game exits, so the Steam shim waits forever. Wait for steam.exe (bounded only when
 * process enumeration fails), become a system process, then leave when wineserver
 * begins shutting down. */
static HANDLE become_system_process(void)
{
    int failures = 0;
    for (;;) {
        int found = steam_process_exists();
        if (found > 0) break;
        if (found < 0 && ++failures >= 20) break;
        if (found == 0) failures = 0;
        Sleep(50);
    }
    HANDLE shutdown = NULL;
    NTSTATUS status = NtSetInformationProcess(GetCurrentProcess(),
        (PROCESSINFOCLASS)1000, &shutdown, sizeof(shutdown));
    if (status != 0 || !shutdown) {
        fprintf(stderr, "discord-bridge: could not become a system process (0x%lx)\n", (unsigned long)status);
        fflush(stderr);
        return NULL;
    }
    return shutdown;
}

int main(int argc, char **argv)
{
    WSADATA wsa;
    if (argc < 2) {
        fprintf(stderr, "usage: discord-bridge.exe <relay-port>\n");
        return 2;
    }
    const char *token = getenv("BRIDGEPLAY_DISCORD_TOKEN");
    if (!token || strlen(token) != 32) {
        fprintf(stderr, "discord-bridge: BRIDGEPLAY_DISCORD_TOKEN must be 32 characters\n");
        return 2;
    }
    memcpy(g_token, token, 32);
    g_token[32] = 0;
    g_port = atoi(argv[1]);
    if (g_port <= 0 || g_port > 65535) {
        fprintf(stderr, "discord-bridge: invalid port\n");
        return 2;
    }
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        fprintf(stderr, "discord-bridge: WSAStartup failed\n");
        return 1;
    }
    fprintf(stderr, "discord-bridge: pipes discord-ipc-0..9 -> 127.0.0.1:%d\n", g_port);
    fflush(stderr);
    for (int i = 0; i < 10; i++) {
        HANDLE th = CreateThread(NULL, 0, accept_thread, (LPVOID)(intptr_t)i, 0, NULL);
        if (th) CloseHandle(th);
    }
    HANDLE shutdown = become_system_process();
    if (!shutdown) return 1;
    WaitForSingleObject(shutdown, INFINITE);
    return 0;
}
