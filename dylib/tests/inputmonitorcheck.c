// steam-input-access: the line Steam writes for the app, with IOHIDCheckAccess and
// IOHIDRequestAccess faked by a scripted sequence of answers.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include "../feats/input_monitor.c"

static int fails;
#define CHECK(what, cond) do { \
    if (cond) printf("  ok   %s\n", what); \
    else { printf("  FAIL %s\n", what); fails++; } \
} while (0)

static IOHIDAccessType script[16];
static int script_len, checks, requests, waits;
static char path[1024];
static char seen[16][16]; // file content after each wait

static IOHIDAccessType fake_check(IOHIDRequestType type) {
    (void)type;
    int i = checks < script_len ? checks : script_len - 1;
    checks++;
    return script[i];
}
static bool fake_request(IOHIDRequestType type) { (void)type; requests++; return true; }

static void read_file(char *out, size_t cap) {
    out[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return;
    size_t n = fread(out, 1, cap - 1, f);
    out[n] = 0;
    fclose(f);
}
static bool fake_wait(void) {
    if (checks >= script_len) return false;
    if (waits < 16) read_file(seen[waits], sizeof seen[0]);
    waits++;
    return true;
}

static const np_input_monitor_ops_t ops = { fake_check, fake_request, fake_wait };

static void run(const IOHIDAccessType *answers, int n) {
    memcpy(script, answers, sizeof(*answers) * (size_t)n);
    script_len = n;
    checks = requests = waits = 0;
    memset(seen, 0, sizeof seen);
    np_input_monitor_run(path, &ops);
}

static int log_lines(const char *log, const char *needle) {
    int count = 0;
    for (const char *p = log; (p = strstr(p, needle)); p++) count++;
    return count;
}

int main(void) {
    char dir[] = "/tmp/inputmonitorcheck.XXXXXX";
    if (!mkdtemp(dir)) { perror("mkdtemp"); return 1; }
    snprintf(path, sizeof path, "%s/" NP_INPUT_MONITOR_FILE, dir);
    char logpath[1100];
    snprintf(logpath, sizeof logpath, "%s/log", dir);
    np_log_file = fopen(logpath, "w");
    setlinebuf(np_log_file);
    char buf[64];

    CHECK("words", !strcmp(np_input_monitor_word(kIOHIDAccessTypeGranted), "granted")
          && !strcmp(np_input_monitor_word(kIOHIDAccessTypeDenied), "denied")
          && !strcmp(np_input_monitor_word(kIOHIDAccessTypeUnknown), "unknown"));

    puts("granted at start");
    run((IOHIDAccessType[]){ kIOHIDAccessTypeGranted }, 1);
    read_file(buf, sizeof buf);
    CHECK("file says granted", !strcmp(buf, "granted\n"));
    CHECK("no request, single check", requests == 0 && waits == 0 && checks == 1);

    puts("granted again: the file is rewritten on every Steam start");
    struct stat before, after;
    utimes(path, (struct timeval[]){ { 1, 0 }, { 1, 0 } });
    stat(path, &before);
    run((IOHIDAccessType[]){ kIOHIDAccessTypeGranted }, 1);
    stat(path, &after);
    CHECK("mtime refreshed", after.st_mtime > before.st_mtime);

    puts("undecided: asks once, then polls for changes");
    run((IOHIDAccessType[]){ kIOHIDAccessTypeUnknown, kIOHIDAccessTypeUnknown,
                             kIOHIDAccessTypeDenied, kIOHIDAccessTypeDenied,
                             kIOHIDAccessTypeGranted }, 5);
    CHECK("asked macOS once", requests == 1);
    CHECK("polled through the grant", waits == 3 && checks == 5);
    CHECK("unknown while waiting on the prompt", !strcmp(seen[0], "unknown\n"));
    CHECK("denied after the user said no", !strcmp(seen[1], "denied\n") && !strcmp(seen[2], "denied\n"));
    read_file(buf, sizeof buf);
    CHECK("granted at the end", !strcmp(buf, "granted\n"));

    puts("denied at start: no prompt, polls");
    run((IOHIDAccessType[]){ kIOHIDAccessTypeDenied, kIOHIDAccessTypeGranted }, 2);
    CHECK("no request when denied", requests == 0 && waits == 1);

    puts("granted at start: detects revocation");
    run((IOHIDAccessType[]){ kIOHIDAccessTypeGranted, kIOHIDAccessTypeDenied }, 2);
    read_file(buf, sizeof buf);
    CHECK("revoked access reported without prompting", !strcmp(buf, "denied\n") && requests == 0);

    puts("publish only writes on a change");
    unlink(path);
    const char *last = np_input_monitor_publish(path, kIOHIDAccessTypeDenied, "denied", 0);
    CHECK("same word, no write", !strcmp(last, "denied") && access(path, F_OK) != 0);
    last = np_input_monitor_publish(path, kIOHIDAccessTypeGranted, last, 0);
    read_file(buf, sizeof buf);
    CHECK("changed word written", !strcmp(last, "granted") && !strcmp(buf, "granted\n"));

    puts("a failed write is ignored");
    char bad[1100];
    snprintf(bad, sizeof bad, "%s/missing/" NP_INPUT_MONITOR_FILE, dir);
    last = np_input_monitor_publish(bad, kIOHIDAccessTypeGranted, NULL, 1);
    CHECK("keeps the old word", last == NULL);

    fclose(np_log_file);
    np_log_file = NULL;
    size_t log_len = 0;
    uint8_t *raw = np_read_whole_file(logpath, &log_len);
    // np_read_whole_file adds no terminator, and log_lines searches with strstr.
    char *log = raw ? calloc(log_len + 1, 1) : NULL;
    if (log) memcpy(log, raw, log_len);
    free(raw);
    // Runs above: granted, granted, unknown>denied>granted, denied>granted, granted>denied, publish granted.
    CHECK("one log line per change", log
          && log_lines(log, "input monitoring: granted") == 6
          && log_lines(log, "input monitoring: denied") == 3
          && log_lines(log, "input monitoring: unknown") == 1);
    free(log);

    char cmd[1200];
    snprintf(cmd, sizeof cmd, "ls '%s' | grep tmp", dir);
    FILE *p = popen(cmd, "r");
    CHECK("no temp files left", p && fgetc(p) == EOF);
    if (p) pclose(p);
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", dir);
    system(cmd);

    if (fails) { printf("==> inputmonitorcheck: %d failed\n", fails); return 1; }
    puts("==> inputmonitorcheck: the status file follows Input Monitoring");
    return 0;
}
