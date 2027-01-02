// Mac and Windows app lists for the Steam macOS library filter
#include "nativeplatform.h"
#include "../util/file.h"
#include "../util/log.h"

#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <notify.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define OUTPUT_MAX (4u << 20)

#ifndef PLATFORM_NOTIFY_NAME
#define PLATFORM_NOTIFY_NAME "com.bridgeplay.platforms.%u"
#endif

// sp.js is held up until this returns.
#ifndef HELPER_TIMEOUT_MS
#define HELPER_TIMEOUT_MS 10000
#endif

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static char *read_output(int fd, pid_t pid, long long deadline) {
    char *buf = malloc(OUTPUT_MAX + 1);
    size_t len = 0;
    while (buf) {
        long long left = deadline - now_ms();
        struct pollfd p = { fd, POLLIN, 0 };
        int ready = left > 0 ? poll(&p, 1, (int)left) : 0;
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) {
            NP_WARN("nativeplatform: appinfo helper timed out");
            kill(pid, SIGKILL);
            free(buf);
            return NULL;
        }
        ssize_t n = read(fd, buf + len, OUTPUT_MAX - len);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) break;
        if (n < 0 || (len += (size_t)n) == OUTPUT_MAX) {
            kill(pid, SIGKILL);
            free(buf);
            return NULL;
        }
    }
    if (buf) buf[len] = '\0';
    return buf;
}

static char *run_helper(int timeout_ms) {
    const char *home = np_home_dir();
    if (!home) return NULL;
    char tool[PATH_MAX], vdf[PATH_MAX];
    np_support_path(tool, sizeof(tool), home, "appinfo");
    snprintf(vdf, sizeof(vdf), "%s/Library/Application Support/Steam/appcache/appinfo.vdf", home);

    int fds[2];
    if (pipe(fds) != 0) return NULL;
    fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(fds[0]);
        close(fds[1]);
        return NULL;
    }
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return NULL;
    }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setsigdefault(&attr, &all);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT);
    char *argv[] = { tool, vdf, "--platforms", NULL };
    pid_t pid;
    long long deadline = now_ms() + timeout_ms;
    int rc = posix_spawn(&pid, tool, &actions, &attr, argv, *_NSGetEnviron());
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        NP_WARN("nativeplatform: cannot run %s (%d)", tool, rc);
        return NULL;
    }

    char *out = read_output(fds[0], pid, deadline);
    close(fds[0]);
    if (!out) kill(pid, SIGKILL);
    int status = 0;
    pid_t done;
    for (;;) {
        done = waitpid(pid, &status, WNOHANG);
        if (done == pid || (done < 0 && errno != EINTR)) break;
        long long left = deadline - now_ms();
        if (left <= 0) {
            if (out) NP_WARN("nativeplatform: appinfo helper timed out before exiting");
            kill(pid, SIGKILL);
            free(out);
            out = NULL;
            while ((done = waitpid(pid, &status, 0)) < 0 && errno == EINTR) {}
            break;
        }
        poll(NULL, 0, (int)(left < 10 ? left : 10));
    }
    if (done != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        if (out) NP_WARN("nativeplatform: appinfo helper failed (status %d)", status);
        free(out);
        return NULL;
    }
    return out;
}

static const char *take_list(const char **at, const char *key, size_t *len) {
    size_t key_len = strlen(key);
    if (strncmp(*at, key, key_len) != 0) return NULL;
    const char *list = *at + key_len;
    const char *p = list;
    while (*p >= '0' && *p <= '9') {
        while (*p >= '0' && *p <= '9') p++;
        if (*p != ',') break;
        if (p[1] < '0' || p[1] > '9') return NULL;
        p++;
    }
    if (*p != '\n') return NULL;
    *len = (size_t)(p - list);
    *at = p + 1;
    return list;
}

typedef struct {
    const char *mac, *windows;
    size_t mac_len, windows_len;
} platform_lists_t;

static char *read_lists(platform_lists_t *lists, int timeout_ms) {
    char *out = run_helper(timeout_ms);
    if (!out) return NULL;
    const char *at = out;
    lists->mac = take_list(&at, "mac=", &lists->mac_len);
    lists->windows = lists->mac ? take_list(&at, "windows=", &lists->windows_len) : NULL;
    if (!lists->windows || *at) {
        NP_WARN("nativeplatform: appinfo helper printed something unexpected");
        free(out);
        return NULL;
    }
    return out;
}

// Steam Helper serves the Library in a separate process. A reload tells the
// client to re-read its own helper, never to trust IDs from a notification.
static void notification_name(char name[96]) {
    snprintf(name, 96, PLATFORM_NOTIFY_NAME, (unsigned)getuid());
}

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t *g_mac;
static size_t g_count;
static _Atomic int g_ready;

static int compare_id(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

static int refresh_mac(int timeout_ms) {
    platform_lists_t lists;
    char *out = read_lists(&lists, timeout_ms);
    if (!out) return 0;

    size_t count = lists.mac_len ? 1 : 0;
    for (size_t i = 0; i < lists.mac_len; i++) count += lists.mac[i] == ',';
    uint32_t *ids = count ? malloc(count * sizeof(*ids)) : NULL;
    if (count && !ids) { free(out); return 0; }
    const char *p = lists.mac;
    for (size_t i = 0; i < count; i++) {
        char *end;
        unsigned long id = strtoul(p, &end, 10);
        if (id > UINT32_MAX) { free(ids); free(out); return 0; }
        ids[i] = (uint32_t)id;
        p = end + 1;
    }
    free(out);
    if (count) qsort(ids, count, sizeof(*ids), compare_id);
    pthread_mutex_lock(&g_lock);
    uint32_t *old = g_mac;
    g_mac = ids;
    g_count = count;
    atomic_store(&g_ready, 1);
    pthread_mutex_unlock(&g_lock);
    free(old);
    return 1;
}

// Called once before installing the client hooks. Serialize the first read
// with reloads so a slower startup read cannot replace a newer list.
void np_nativeplatform_start(void) {
    dispatch_queue_t queue = dispatch_queue_create("com.bridgeplay.platforms", DISPATCH_QUEUE_SERIAL);
    dispatch_sync(queue, ^{
        char name[96];
        notification_name(name);
        int token;
        if (notify_register_dispatch(name, &token, queue, ^(int unused) {
                refresh_mac(HELPER_TIMEOUT_MS);
            }) != NOTIFY_STATUS_OK)
            NP_WARN("nativeplatform: Library refresh notifications unavailable");
        // A failed first read leaves automatic tool selection pending until a Library reload.
        refresh_mac(1500);
    });
    dispatch_release(queue);
}

int np_nativeplatform_ready(void) {
    return atomic_load(&g_ready);
}

int np_nativeplatform_has_mac(uint32_t appid) {
    if (!appid) return 0;
    pthread_mutex_lock(&g_lock);
    int found = g_count && bsearch(&appid, g_mac, g_count, sizeof(*g_mac), compare_id);
    pthread_mutex_unlock(&g_lock);
    return found;
}

char *np_nativeplatform_javascript(void) {
    platform_lists_t lists;
    char *out = read_lists(&lists, HELPER_TIMEOUT_MS);
    if (!out) return NULL;
    size_t cap = lists.mac_len + lists.windows_len + 128;
    char *js = malloc(cap);
    if (js) {
        snprintf(js, cap,
                 "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([%.*s]),windows:new Set([%.*s])};\n",
                 (int)lists.mac_len, lists.mac, (int)lists.windows_len, lists.windows);
        char name[96];
        notification_name(name);
        notify_post(name);
    }
    free(out);
    return js;
}
