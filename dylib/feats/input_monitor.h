// Input Monitoring status as Steam sees it, for the app: steam-input-access in the support
// folder holds one line, granted, denied or unknown.
#ifndef NOTPROTON_FEATS_INPUT_MONITOR_H
#define NOTPROTON_FEATS_INPUT_MONITOR_H

#include <IOKit/hidsystem/IOHIDLib.h>

#define NP_INPUT_MONITOR_FILE "steam-input-access"

typedef struct {
    IOHIDAccessType (*check)(IOHIDRequestType);
    bool (*request)(IOHIDRequestType);
    void (*wait)(void);
} np_input_monitor_ops_t;

const char *np_input_monitor_word(IOHIDAccessType access);
// Writes path when force is set or the word differs from *last, logging a change. Returns
// the word now held (or *last when the write failed).
const char *np_input_monitor_publish(const char *path, IOHIDAccessType access,
                                     const char *last, int force);
// Asks macOS once when undecided, then re-checks until granted. Runs on its own thread.
void np_input_monitor_run(const char *path, const np_input_monitor_ops_t *ops);
// steam_osx: starts the detached thread; never blocks the caller.
void np_input_monitor_start(void);

#endif
