// Mac and Windows app lists for the Steam macOS library filter
#include "nativeplatform.h"
#include "../util/file.h"
#include "../util/log.h"

#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <notify.h>
#include <pthread.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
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

static char *run_helper(void) {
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
    long long deadline = now_ms() + HELPER_TIMEOUT_MS;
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
    const char *mac, *windows, *mac64, *mac32;
    size_t mac_len, windows_len, mac64_len, mac32_len;
} platform_lists_t;

static int parse_lists(const char *out, platform_lists_t *lists) {
    const char *at = out;
    lists->mac = take_list(&at, "mac=", &lists->mac_len);
    lists->windows = take_list(&at, "windows=", &lists->windows_len);
    if (!lists->mac || !lists->windows) return 0;
    lists->mac64 = strncmp(at, "mac64=", 6) ? "" : take_list(&at, "mac64=", &lists->mac64_len);
    lists->mac32 = strncmp(at, "mac32=", 6) ? "" : take_list(&at, "mac32=", &lists->mac32_len);
    return lists->mac64 && lists->mac32 && !*at;
}

// The Library and the client run in different processes. A reload signals
// the client to read its own helper. No app data comes from the notification.
static _Atomic int g_ready, g_changed;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t *g_legacy;
static size_t g_count;

static void notification_name(char name[96]) {
    snprintf(name, 96, "com.bridgeplay.platforms.%u", (unsigned)getuid());
}

static int contains_id(const char *list, size_t len, const char *id, size_t digits) {
    for (const char *p = list, *end = list + len; p < end;) {
        const char *next = memchr(p, ',', (size_t)(end - p));
        if (!next) next = end;
        if ((size_t)(next - p) == digits && !memcmp(p, id, digits)) return 1;
        if (next == end) break;
        p = next + 1;
    }
    return 0;
}

static int compare_id(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

// Never launch the helper or allocate a list in a compatibility hook.
static void refresh(void) {
    char *out = run_helper();
    platform_lists_t lists = {0};
    uint32_t *legacy = NULL;
    size_t used = 0;
    if (!out || !parse_lists(out, &lists)) {
        free(out);
        return; // A transient read failure must not erase a good snapshot.
    }
    if (lists.mac32_len) {
        size_t count = 1;
        for (size_t i = 0; i < lists.mac32_len; i++) count += lists.mac32[i] == ',';
        legacy = calloc(count, sizeof(*legacy));
        if (!legacy) { free(out); return; }
        const char *p = lists.mac32;
        while (*p != '\n') {
            char *next;
            unsigned long id = strtoul(p, &next, 10);
            size_t n = (size_t)(next - p);
            if (id && id <= UINT32_MAX && contains_id(lists.windows, lists.windows_len, p, n) &&
                contains_id(lists.mac, lists.mac_len, p, n) && !contains_id(lists.mac64, lists.mac64_len, p, n))
                legacy[used++] = (uint32_t)id;
            p = *next == ',' ? next + 1 : next;
        }
        qsort(legacy, used, sizeof(*legacy), compare_id);
    }
    free(out);
    pthread_mutex_lock(&g_lock);
    uint32_t *old = g_legacy;
    int changed = used != g_count || (used && memcmp(old, legacy, used * sizeof(*legacy)));
    g_legacy = legacy;
    g_count = used;
    pthread_mutex_unlock(&g_lock);
    free(old);
    if (changed && atomic_load(&g_ready)) atomic_store(&g_changed, 1);
}

void np_nativeplatform_prepare(void) {
    refresh();
    atomic_store(&g_ready, 1);
}

// One serial queue per client. Only the loader calls this at startup.
void np_nativeplatform_watch(void) {
    char name[96];
    notification_name(name);
    dispatch_queue_t queue = dispatch_queue_create("com.bridgeplay.platforms", DISPATCH_QUEUE_SERIAL);
    int token;
    if (notify_register_dispatch(name, &token, queue, ^(int unused) {
            (void)unused;
            refresh();
        }) != NOTIFY_STATUS_OK)
        NP_WARN("nativeplatform: Library refresh notifications unavailable");
    dispatch_release(queue);
}

int np_nativeplatform_ready(void) {
    return atomic_load(&g_ready);
}

int np_nativeplatform_take_change(void) {
    return atomic_exchange(&g_changed, 0);
}

int np_nativeplatform_prefers_windows(uint32_t appid) {
    if (!np_nativeplatform_ready()) return 0;
    pthread_mutex_lock(&g_lock);
    int found = g_count && bsearch(&appid, g_legacy, g_count, sizeof(*g_legacy), compare_id) != NULL;
    pthread_mutex_unlock(&g_lock);
    return found;
}

char *np_nativeplatform_javascript(void) {
    char *out = run_helper();
    if (!out) return NULL;
    platform_lists_t lists = {0};
    if (!parse_lists(out, &lists)) {
        NP_WARN("nativeplatform: appinfo helper printed something unexpected");
        free(out);
        return NULL;
    }
    size_t cap = lists.mac_len + lists.windows_len + lists.mac64_len + lists.mac32_len + 192;
    char *js = malloc(cap);
    if (js)
        snprintf(js, cap,
                 "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([%.*s]),windows:new Set([%.*s]),"
                 "mac64:new Set([%.*s]),mac32:new Set([%.*s])};\n",
                 (int)lists.mac_len, lists.mac, (int)lists.windows_len, lists.windows,
                 (int)lists.mac64_len, lists.mac64, (int)lists.mac32_len, lists.mac32);
    free(out);
    if (js) {
        char name[96];
        notification_name(name);
        notify_post(name);
    }
    return js;
}
