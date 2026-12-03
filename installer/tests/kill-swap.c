#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static int at(const char *point)
{
    const char *actual = getenv("BRIDGEPLAY_TEST_SWAP_POINT");
    return actual && strcmp(actual, point) == 0;
}

static int interrupted_mkdir(const char *path, mode_t mode)
{
    int result = mkdir(path, mode);
    if (result == 0 && at("stage") && strstr(path, "/.BridgeplayStage-"))
        kill(getpid(), SIGKILL);
    return result;
}

static int interrupted_clone(const char *from, const char *to, int flags)
{
    if (at("backup-copy") && strstr(to, "/.BridgeplayStage-"))
        kill(getpid(), SIGKILL);
    return clonefile(from, to, flags);
}

static int interrupted_rename(const char *from, const char *to, unsigned int flags)
{
    const char *target = getenv("BRIDGEPLAY_TEST_SWAP_TARGET");
    int live = target && strcmp(target, to) == 0;
    const char *name = strrchr(to, '/');
    int backup = name && strcmp(name, "/.Bridgeplay.app.previous") == 0;
    if ((live && at("before-live")) || (backup && at("before-backup")))
        kill(getpid(), SIGKILL);
    int result = renamex_np(from, to, flags);
    if (result == 0 && ((live && at("after-live")) || (backup && at("after-backup"))))
        kill(getpid(), SIGKILL);
    return result;
}

#define INTERPOSE(replacement, original) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { __typeof__(&replacement) new_call; __typeof__(&original) old_call; } \
    hook_##original = { replacement, original }

INTERPOSE(interrupted_mkdir, mkdir);
INTERPOSE(interrupted_clone, clonefile);
INTERPOSE(interrupted_rename, renamex_np);
