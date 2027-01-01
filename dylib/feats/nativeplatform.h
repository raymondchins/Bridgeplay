// Mac and Windows app lists for the Steam macOS library filter
#ifndef NOTPROTON_FEATS_NATIVEPLATFORM_H
#define NOTPROTON_FEATS_NATIVEPLATFORM_H

#include <stdint.h>

// Load on the client loader thread, then refresh off the Steam job thread.
void np_nativeplatform_prepare(void);
void np_nativeplatform_watch(void);
int np_nativeplatform_ready(void);
int np_nativeplatform_take_change(void);
int np_nativeplatform_prefers_windows(uint32_t appid);
char *np_nativeplatform_javascript(void);

#endif // NOTPROTON_FEATS_NATIVEPLATFORM_H
