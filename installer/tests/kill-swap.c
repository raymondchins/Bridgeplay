#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int interrupted_rename(const char *from, const char *to, unsigned int flags)
{
    const char *target = getenv("BRIDGEPLAY_TEST_SWAP_TARGET");
    const char *point = getenv("BRIDGEPLAY_TEST_SWAP_POINT");
    int publishing = target && point && strcmp(target, to) == 0 && flags == RENAME_SWAP;
    if (publishing && strcmp(point, "before") == 0)
        kill(getpid(), SIGKILL);
    const char *name = strrchr(to, '/');
    if (point && strcmp(point, "backup-error") == 0 && name &&
        strcmp(name, "/.Bridgeplay.app.previous") == 0) {
        errno = EACCES;
        return -1;
    }
    int result = renamex_np(from, to, flags);
    if (publishing && result == 0 && strcmp(point, "after") == 0)
        kill(getpid(), SIGKILL);
    return result;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    int (*replacement)(const char *, const char *, unsigned int);
    int (*original)(const char *, const char *, unsigned int);
} swap_hook = { interrupted_rename, renamex_np };
