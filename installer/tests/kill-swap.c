// Test hook for the installer smoke tests, loaded with DYLD_INSERT_LIBRARIES.
//   BRIDGEPLAY_TEST_SWAP_TARGET  a path; the process is killed at the rename or mkdir that ends there
//   BRIDGEPLAY_TEST_SWAP_POINT   before or after that rename, or before-mkdir
//   BRIDGEPLAY_TEST_NO_SWAP=1    RENAME_SWAP fails with ENOTSUP, as on HFS+
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Splits PATH into its resolved parent folder and last name. basename() and dirname() share a
// static buffer on macOS, so they are not used.
static int split(const char *path, char *parent, const char **name)
{
    const char *slash = strrchr(path, '/');
    char folder[PATH_MAX];
    if (!slash) return 0;
    snprintf(folder, sizeof folder, "%.*s", (int)(slash - path), path);
    *name = slash + 1;
    return realpath(folder[0] ? folder : "/", parent) != NULL;
}

// Whether DIRFD/NAME is the checkpoint path, comparing resolved parent folders.
static int is_checkpoint(int dirfd, const char *name)
{
    const char *target = getenv("BRIDGEPLAY_TEST_SWAP_TARGET");
    char want[PATH_MAX], have[PATH_MAX], folder[PATH_MAX];
    const char *want_name, *have_name;
    if (!target || !split(target, want, &want_name)) return 0;
    if (strchr(name, '/')) {
        if (!split(name, have, &have_name)) return 0;
    } else {
        if (dirfd == AT_FDCWD ? !getcwd(folder, sizeof folder) : fcntl(dirfd, F_GETPATH, folder) != 0) return 0;
        if (!realpath(folder, have)) return 0;
        have_name = name;
    }
    return strcmp(want, have) == 0 && strcmp(want_name, have_name) == 0;
}

static int point_is(const char *point)
{
    const char *value = getenv("BRIDGEPLAY_TEST_SWAP_POINT");
    return value && strcmp(value, point) == 0;
}

static int kill_at_renameat(int fromfd, const char *from, int tofd, const char *to, unsigned int flags)
{
    int checkpoint = is_checkpoint(tofd, to);
    if (checkpoint && point_is("before")) kill(getpid(), SIGKILL);
    if ((flags & RENAME_SWAP) && getenv("BRIDGEPLAY_TEST_NO_SWAP")) {
        errno = ENOTSUP;
        return -1;
    }
    int result = renameatx_np(fromfd, from, tofd, to, flags);
    if (result == 0 && checkpoint && point_is("after")) kill(getpid(), SIGKILL);
    return result;
}

static int kill_at_rename(const char *from, const char *to, unsigned int flags)
{
    return kill_at_renameat(AT_FDCWD, from, AT_FDCWD, to, flags);
}

static int kill_at_mkdirat(int dirfd, const char *path, mode_t mode)
{
    if (point_is("before-mkdir") && is_checkpoint(dirfd, path)) kill(getpid(), SIGKILL);
    return mkdirat(dirfd, path, mode);
}

static int kill_at_mkdir(const char *path, mode_t mode)
{
    return kill_at_mkdirat(AT_FDCWD, path, mode);
}

#define INTERPOSE(replacement, original)                                                  \
    __attribute__((used, section("__DATA,__interpose"))) static const struct {            \
        __typeof__(&replacement) r;                                                       \
        __typeof__(&original) o;                                                          \
    } interpose_##original = {replacement, original}

INTERPOSE(kill_at_renameat, renameatx_np);
INTERPOSE(kill_at_rename, renamex_np);
INTERPOSE(kill_at_mkdirat, mkdirat);
INTERPOSE(kill_at_mkdir, mkdir);
