// Exercise the same synchronous refresh the notification handler runs.
#include "../feats/nativeplatform.c"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int   np_log_level = -1;
FILE *np_log_file;

static int g_wrong;
static char g_tool[PATH_MAX];

static void helper(const char *script) {
    unlink(g_tool);
    if (!script) return;
    FILE *f = fopen(g_tool, "w");
    if (!f) { printf("WRONG: cannot write %s\n", g_tool); g_wrong = 1; return; }
    fprintf(f, "#!/bin/sh\n%s\n", script);
    fclose(f);
    chmod(g_tool, 0755);
}

static void expect(const char *what, const char *script, const char *want) {
    helper(script);
    char *got = np_nativeplatform_javascript();
    if (want ? !got || strcmp(got, want) != 0 : got != NULL) {
        printf("WRONG: %s gave %s\n", what, got ? got : "nothing");
        g_wrong = 1;
    }
    free(got);
}

static void check_mac(uint32_t appid, int want) {
    for (int i = 0; i < 200; i++) {
        if (np_nativeplatform_has_mac(appid) == want) return;
        usleep(10000);
    }
    printf("WRONG: client Mac list for %u expected %d\n", appid, want);
    g_wrong = 1;
}

int main(void) {
    char home[] = "/tmp/np-nativeplatform-XXXXXX";
    if (!mkdtemp(home)) { perror("mkdtemp"); return 1; }
    setenv("HOME", home, 1);
    np_support_path(g_tool, sizeof(g_tool), home, "appinfo");
    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/Library", home);
    mkdir(dir, 0755);
    snprintf(dir, sizeof(dir), "%s/Library/Application Support", home);
    mkdir(dir, 0755);
    snprintf(dir, sizeof(dir), "%s", g_tool);
    *strrchr(dir, '/') = '\0';
    mkdir(dir, 0755);

    expect("two lists", "[ \"$2\" = --platforms ] || exit 2\nprintf 'mac=20,30\\nwindows=10\\n'",
           "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([20,30]),windows:new Set([10])};\n");
    expect("empty lists", "printf 'mac=\\nwindows=\\n'",
           "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([]),windows:new Set([])};\n");
    expect("no helper", NULL, NULL);
    expect("a helper that fails", "printf 'mac=1\\nwindows=2\\n'; exit 1", NULL);
    expect("script in a list", "printf 'mac=1,2]);alert(1);//\\nwindows=\\n'", NULL);
    expect("a trailing comma", "printf 'mac=1,\\nwindows=2\\n'", NULL);
    expect("a swapped order", "printf 'windows=2\\nmac=1\\n'", NULL);
    expect("an extra line", "printf 'mac=1\\nwindows=2\\nlinux=3\\n'", NULL);
    expect("no newline at the end", "printf 'mac=1\\nwindows=2'", NULL);
    expect("a helper that stalls after closing stdout",
           "printf 'mac=1\\nwindows=2\\n'; exec 1>&-; exec /bin/sleep 3", NULL);
    expect("a helper that stalls without output", "exec /bin/sleep 3", NULL);

    char marker[PATH_MAX];
    snprintf(marker, sizeof(marker), "%s/read", home);
    helper(": > \"$HOME/read\"; exit 1");
    np_nativeplatform_start();
    if (unlink(marker) != 0) { puts("WRONG: startup did not read the list"); g_wrong = 1; }
    if (np_nativeplatform_ready()) { puts("WRONG: a failed first read is not an empty list"); g_wrong = 1; }
    expect("first valid list", "printf 'mac=447530,304430,48\\nwindows=359320,304430,447530\\n'",
           "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([447530,304430,48]),windows:new Set([359320,304430,447530])};\n");
    check_mac(304430, 1);
    check_mac(447530, 1);
    check_mac(48, 1);
    check_mac(30443, 0);
    check_mac(359320, 0);
    check_mac(0, 0);
    helper("exit 1");
    if (refresh_mac(HELPER_TIMEOUT_MS) || !np_nativeplatform_ready() || !np_nativeplatform_has_mac(447530)) {
        puts("WRONG: a failed refresh must keep the last good list");
        g_wrong = 1;
    }
    expect("Library reload", "printf 'mac=48000\\nwindows=359320,48000\\n'",
           "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([48000]),windows:new Set([359320,48000])};\n");
    check_mac(48000, 1);
    check_mac(304430, 0);
    expect("empty Mac reload", "printf 'mac=\\nwindows=359320\\n'",
           "window.__NOTPROTON_NATIVE_PLATFORM__={mac:new Set([]),windows:new Set([359320])};\n");
    check_mac(48000, 0);
    if (!np_nativeplatform_ready()) { puts("WRONG: a valid empty list is ready"); g_wrong = 1; }

    helper(NULL);
    rmdir(dir);
    snprintf(dir, sizeof(dir), "%s/Library/Application Support", home);
    rmdir(dir);
    snprintf(dir, sizeof(dir), "%s/Library", home);
    rmdir(dir);
    rmdir(home);
    if (!g_wrong) printf("==> nativeplatform: helper output checked, bad output refused\n");
    return g_wrong;
}
