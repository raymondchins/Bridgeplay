#!/bin/sh
# Decode H.264 to NV12 with the H.264 decoder MFT under a WineCX runner, in a throwaway
# copy of the runner and a throwaway prefix. Nothing under ENGINE is written.
#   winegstreamer-patch/test.sh ENGINE [WINEGSTREAMER_X86_64 WINEGSTREAMER_I386]
# ENGINE is a runner's CrossOver folder; the DLLs, when given, replace the copy's own.
# FORCE=1 also decodes when NV12 is not listed. Needs ffmpeg and mingw-w64.
set -eu
engine=${1:?pass a WineCX runner CrossOver folder}
here=$(cd "$(dirname "$0")" && pwd)
[ -x "$engine/bin/wine" ] || { echo "no $engine/bin/wine" >&2; exit 1; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/wgst-nv12.XXXXXX") || exit 1
[ -n "$tmp" ] && [ -d "$tmp" ] || exit 1
export WINEPREFIX="$tmp/prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d" \
    GST_REGISTRY_1_0="$tmp/gst.bin"
cleanup() {
    [ -x "$tmp/wine/bin/wineserver" ] && "$tmp/wine/bin/wineserver" -k 2>/dev/null || true
    rm -rf "$tmp"
}
trap cleanup EXIT INT TERM

cp -c -R "$engine" "$tmp/wine" 2>/dev/null || { rm -rf "$tmp/wine"; cp -R "$engine" "$tmp/wine"; }
if [ $# -ge 3 ]; then
    cp "$2" "$tmp/wine/lib/wine/x86_64-windows/winegstreamer.dll"
    cp "$3" "$tmp/wine/lib/wine/i386-windows/winegstreamer.dll"
fi
shasum -a 256 "$tmp/wine/lib/wine/x86_64-windows/winegstreamer.dll" "$tmp/wine/lib/wine/i386-windows/winegstreamer.dll" |
    sed "s|$tmp/wine/||"

for arch in x86_64 i686; do
    "$arch-w64-mingw32-gcc" -O2 -Wall -o "$tmp/test-$arch.exe" "$here/test-h264-nv12.c" -lmfplat -ld3d11 -lole32
done
for size in 640x360 202x114; do
    ffmpeg -v error -f lavfi -i "color=c=0x2060C0:s=$size:d=1" -frames:v 1 -c:v libx264 -profile:v baseline \
        -pix_fmt yuv420p -bf 0 -x264-params no-info=1 -bsf:v h264_mp4toannexb -f h264 "$tmp/$size.h264"
done

# No display driver: wineboot's progress dialog and the test open no window.
mkdir -p "$WINEPREFIX"
printf 'WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Drivers]\n"Graphics"="null"\n' > "$WINEPREFIX/user.reg"
"$tmp/wine/bin/wine" wineboot -i >/dev/null 2>&1
"$tmp/wine/bin/wineserver" -w

fails=0 d3d11=passed
run() { # ARCH SIZE MODE
    echo "== $1 $2 $3"
    w=${2%x*} h=${2#*x}
    if ! "$tmp/wine/bin/wine" "$tmp/test-$1.exe" "Z:$tmp/$2.h264" "$w" "$h" "$3" \
        ${FORCE:+force} > "$tmp/out" 2>/dev/null; then
        if [ "$3" = d3d11 ]; then d3d11=failed; else fails=$((fails + 1)); fi
    fi
    tr -d '\r' < "$tmp/out"
}
run x86_64 640x360 sys
run x86_64 202x114 sys
run i686 640x360 sys
# Not counted: D3DMetal refuses the NV12 textures mfplat makes, with or without this patch (README).
run x86_64 640x360 d3d11
echo "== $fails of 3 system-memory runs failed; D3D11 run $d3d11 (not counted)"
[ "$fails" -eq 0 ]
