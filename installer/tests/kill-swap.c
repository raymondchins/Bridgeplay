#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int kill_at_rename(const char *from, const char *to, unsigned int flags)
{
    const char *target = getenv("BRIDGEPLAY_TEST_SWAP_TARGET");
    const char *point = getenv("BRIDGEPLAY_TEST_SWAP_POINT");
    int checkpoint = target && point && strcmp(target, to) == 0;
    if (checkpoint && strcmp(point, "before") == 0)
        kill(getpid(), SIGKILL);
    int result = renamex_np(from, to, flags);
    if (result == 0 && checkpoint && strcmp(point, "after") == 0)
        kill(getpid(), SIGKILL);
    return result;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    __typeof__(&kill_at_rename) replacement;
    __typeof__(&renamex_np) original;
} hook = {kill_at_rename, renamex_np};
