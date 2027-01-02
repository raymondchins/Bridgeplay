// Mac and Windows app lists for the Steam macOS library filter
#ifndef NOTPROTON_FEATS_NATIVEPLATFORM_H
#define NOTPROTON_FEATS_NATIVEPLATFORM_H

#include <stdint.h>

void np_nativeplatform_start(void);
// A successful read can legitimately contain zero Mac builds.
int np_nativeplatform_ready(void);
int np_nativeplatform_has_mac(uint32_t appid);
char *np_nativeplatform_javascript(void);

#endif // NOTPROTON_FEATS_NATIVEPLATFORM_H
