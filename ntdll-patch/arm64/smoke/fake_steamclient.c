/* Stand-in for Steam's macOS steamclient.dylib: no Steam contacted. Proves a game's Steam API
 * call crossed x64 PE -> lsteamclient.dll -> unix lsteamclient.so -> native dylib and back. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void say(const char *msg, const char *arg)
{
    const char *log = getenv("FAKE_STEAMCLIENT_LOG");
    FILE *f = log ? fopen(log, "a") : NULL;
    fprintf(f ? f : stderr, "fake-steamclient: %s %s\n", msg, arg ? arg : "");
    if (f) fclose(f);
}

static uintptr_t create_steam_pipe(void *self) { (void)self; say("ISteamClient::CreateSteamPipe", NULL); return 0x4242; }
#define SLOT(n) static uintptr_t slot##n(void *self) { (void)self; say("unexpected vtable slot", #n); return 0; }
SLOT(1) SLOT(2) SLOT(3) SLOT(4) SLOT(5) SLOT(6) SLOT(7) SLOT(8) SLOT(9) SLOT(10) SLOT(11) SLOT(12)
SLOT(13) SLOT(14) SLOT(15) SLOT(16) SLOT(17) SLOT(18) SLOT(19) SLOT(20) SLOT(21) SLOT(22) SLOT(23)
SLOT(24) SLOT(25) SLOT(26) SLOT(27) SLOT(28) SLOT(29) SLOT(30) SLOT(31) SLOT(32) SLOT(33) SLOT(34)
SLOT(35) SLOT(36) SLOT(37) SLOT(38) SLOT(39) SLOT(40)
static void *vtbl[] = { create_steam_pipe, slot1, slot2, slot3, slot4, slot5, slot6, slot7, slot8,
    slot9, slot10, slot11, slot12, slot13, slot14, slot15, slot16, slot17, slot18, slot19, slot20,
    slot21, slot22, slot23, slot24, slot25, slot26, slot27, slot28, slot29, slot30, slot31, slot32,
    slot33, slot34, slot35, slot36, slot37, slot38, slot39, slot40 };
static struct { void **vtbl; } client = { vtbl };

void *CreateInterface(const char *name, int *rc)
{
    say("CreateInterface", name);
    if (rc) *rc = 0;
    return &client;
}
int Steam_BGetCallback(int pipe, void *msg) { (void)pipe; (void)msg; return 0; }
int Steam_GetAPICallResult(int pipe, uint64_t call, void *cb, int len, int exp, int *failed)
{ (void)pipe; (void)call; (void)cb; (void)len; (void)exp; if (failed) *failed = 1; return 0; }
void Steam_FreeLastCallback(int pipe) { (void)pipe; }
void Steam_ReleaseThreadLocalMemory(int exiting) { (void)exiting; }
