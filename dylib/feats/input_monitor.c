// Input Monitoring status for the app. See input_monitor.h.
#include "input_monitor.h"
#include "../util/file.h"
#include "../util/log.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define NP_INPUT_MONITOR_POLL_S 5

const char *np_input_monitor_word(IOHIDAccessType access) {
    switch (access) {
    case kIOHIDAccessTypeGranted: return "granted";
    case kIOHIDAccessTypeDenied:  return "denied";
    default:                      return "unknown";
    }
}

const char *np_input_monitor_publish(const char *path, IOHIDAccessType access,
                                     const char *last, int force) {
    const char *word = np_input_monitor_word(access);
    int changed = !last || strcmp(last, word) != 0;
    if (!force && !changed)
        return last;
    char line[16];
    int len = snprintf(line, sizeof line, "%s\n", word);
    if (np_write_atomic(path, line, (size_t)len) != 0) {
        NP_WARN("input monitoring: could not write %s", path);
        return last;
    }
    if (changed)
        NP_LOG("input monitoring: %s", word);
    return word;
}

void np_input_monitor_run(const char *path, const np_input_monitor_ops_t *ops) {
    IOHIDAccessType access = ops->check(kIOHIDRequestTypeListenEvent);
    // Every Steam start rewrites the file, so its mtime is never older than this start.
    const char *last = np_input_monitor_publish(path, access, NULL, 1);
    if (access == kIOHIDAccessTypeUnknown) {
        NP_LOG("input monitoring: undecided, asking macOS");
        ops->request(kIOHIDRequestTypeListenEvent);
        access = ops->check(kIOHIDRequestTypeListenEvent);
        last = np_input_monitor_publish(path, access, last, 0);
    }
    while (access != kIOHIDAccessTypeGranted) {
        ops->wait();
        access = ops->check(kIOHIDRequestTypeListenEvent);
        last = np_input_monitor_publish(path, access, last, 0);
    }
}

static void poll_wait(void) {
    sleep(NP_INPUT_MONITOR_POLL_S);
}

static void *monitor_thread(void *arg) {
    char *path = arg;
    static const np_input_monitor_ops_t ops = { IOHIDCheckAccess, IOHIDRequestAccess, poll_wait };
    np_input_monitor_run(path, &ops);
    free(path);
    return NULL;
}

void np_input_monitor_start(void) {
    const char *home = np_home_dir();
    if (!home) {
        NP_WARN("input monitoring: no home folder, status file not written");
        return;
    }
    char path[1024];
    np_support_path(path, sizeof path, home, NP_INPUT_MONITOR_FILE);
    char *owned = strdup(path);
    pthread_t thread;
    pthread_attr_t attr;
    if (!owned || pthread_attr_init(&attr) != 0) {
        free(owned);
        NP_WARN("input monitoring: could not start the status thread");
        return;
    }
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&thread, &attr, monitor_thread, owned) != 0) {
        free(owned);
        NP_WARN("input monitoring: could not start the status thread");
    }
    pthread_attr_destroy(&attr);
}
