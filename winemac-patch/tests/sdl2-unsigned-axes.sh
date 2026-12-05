#!/bin/sh
# Compiles UnsignedAxisMask and UnsignedAxisValue exactly as sdl2-iokit-unsigned-axes.patch
# adds them and checks them against the 8BitDo SN30 Pro (2dc8:2101) values from #5856.
set -eu
patch_file=${1:-winemac-patch/sdl2-iokit-unsigned-axes.patch}
cc=${CC:-cc}
if ! command -v "$cc" >/dev/null 2>&1; then
  echo "==> sdl2-unsigned-axes: $cc not found, skipped"
  exit 0
fi
[ -f "$patch_file" ] || { echo "sdl2-unsigned-axes: $patch_file missing" >&2; exit 1; }

dir=$(mktemp -d "${TMPDIR:-/tmp}/sdl2-axes.XXXXXX") || exit 1
case $dir in /*sdl2-axes.*) ;; *) echo "sdl2-unsigned-axes: bad temp dir" >&2; exit 1 ;; esac
trap 'rm -rf "$dir"' EXIT

# The added lines from the first helper's signature to the closing brace of the second.
helpers=$(sed -n 's/^+//p' "$patch_file" |
  awk '/^static Uint32 UnsignedAxisMask\(/ { on = 1 } on { print } on && /^}/ && ++n == 2 { exit }')
[ -n "$helpers" ] || { echo "sdl2-unsigned-axes: helpers not found in $patch_file" >&2; exit 1; }

{
  cat <<'EOF'
#include <stdint.h>
#include <stdio.h>
typedef uint32_t Uint32;
typedef int32_t SInt32;
EOF
  printf '%s\n' "$helpers"
  cat <<'EOF'
static int failures;
#define CHECK(expr) do { if (!(expr)) { printf("FAIL: %s\n", #expr); failures++; } } while (0)

/* SDL's GetHIDScaledCalibratedState, unchanged by the patch, for an element whose range
   the patch set to 0..mask. */
static SInt32 scale(SInt32 value, SInt32 minReport, SInt32 maxReport)
{
    const float deviceScale = 32767 - -32768;
    const float readScale = maxReport - minReport;
    return ((value - minReport) * deviceScale / readScale) + -32768;
}

int main(void)
{
    Uint32 mask = UnsignedAxisMask(-1, 0, 16);
    CHECK(mask == 0xFFFFu);
    /* Only the 16-bit -1..0 case: other sizes and ranges stay as IOKit reports them. */
    CHECK(UnsignedAxisMask(-1, 0, 8) == 0);
    CHECK(UnsignedAxisMask(-1, 0, 32) == 0);
    CHECK(UnsignedAxisMask(0, 65535, 16) == 0);
    CHECK(UnsignedAxisMask(-32768, 32767, 16) == 0);
    CHECK(UnsignedAxisMask(0, 255, 8) == 0);

    /* IOKit sign-extends: 0xFFFF reads -1, 0x8000 reads -32768, 0x7FFF stays 32767. */
    CHECK(UnsignedAxisValue(mask, -1) == 65535);
    CHECK(UnsignedAxisValue(mask, -32768) == 32768);
    CHECK(UnsignedAxisValue(mask, 32767) == 32767);
    CHECK(UnsignedAxisValue(mask, 0) == 0);
    CHECK(UnsignedAxisValue(0, -1) == -1);
    CHECK(UnsignedAxisValue(0, 200) == 200);

    /* A stick at rest (0x7FFF) centres; the extremes reach SDL's full range. */
    SInt32 rest = scale(UnsignedAxisValue(mask, 32767), 0, (SInt32)mask);
    CHECK(rest >= -1 && rest <= 0);
    CHECK(scale(UnsignedAxisValue(mask, 0), 0, (SInt32)mask) == -32768);
    CHECK(scale(UnsignedAxisValue(mask, -1), 0, (SInt32)mask) == 32767);

    if (failures) return 1;
    puts("==> sdl2-unsigned-axes: ok");
    return 0;
}
EOF
} > "$dir/t.c"

"$cc" -std=c99 -Wall -Werror -o "$dir/t" "$dir/t.c"
"$dir/t"
