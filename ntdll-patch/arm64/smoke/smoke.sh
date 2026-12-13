#!/bin/sh
# Pre-Steam smoke test of the ARM64 engine's steamclient redirect (../steamclient.patch).
#
#   smoke.sh "<Bridgeplay ARM64.app>" <bridge dir> <new work dir>
#
# Clones the engine into the work dir, installs lsteamclient the way the app's RunnerPatcher
# does, stages the Steam folder the way compat_run.sh does, and runs a 64-bit and a 32-bit
# test program, directly and through steam.exe. Each one loads Steam's steamclient(64).dll by
# full path and calls CreateInterface("SteamClient020") and CreateSteamPipe. The native side is
# fake_steamclient.c, not Steam's, so nothing reaches the Steam client. Needs clang and
# llvm-mingw's x86_64-w64-mingw32-clang and i686-w64-mingw32-clang on PATH.
set -eu

[ $# = 3 ] || { echo "usage: $0 <Bridgeplay ARM64.app> <bridge dir> <new work dir>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
app=$1 bridge=$2 work=$3
[ -d "$app/Contents/SharedSupport/CrossOver/lib/wine/aarch64-unix" ] || { echo "$app is not an ARM64 engine" >&2; exit 2; }
[ -f "$bridge/steamclient64.dll" ] || { echo "$bridge has no steamclient64.dll" >&2; exit 2; }
[ ! -e "$work" ] || [ -z "$(ls -A "$work")" ] || { echo "$work is not empty" >&2; exit 2; }
mkdir -p "$work"
work=$(cd "$work" && pwd)

engine="$work/$(basename "$app")"
cp -Rc "$app" "$engine"
root="$engine/Contents/SharedSupport/CrossOver"
mkdir -p "$root/lib/wine/x86_64-windows"
cp "$bridge/x86_64-windows/lsteamclient.dll" "$root/lib/wine/x86_64-windows/"
cp "$bridge/i386-windows/lsteamclient.dll" "$root/lib/wine/i386-windows/"
cp "$bridge/aarch64-unix/lsteamclient.so" "$root/lib/wine/aarch64-unix/"

fake="$work/fake-steam"
mkdir -p "$fake"
clang -arch arm64 -dynamiclib -O2 -o "$fake/steamclient.dylib" "$here/fake_steamclient.c"
x86_64-w64-mingw32-clang -O2 -o "$work/sc_test64.exe" "$here/sc_test.c"
i686-w64-mingw32-clang -O2 -o "$work/sc_test32.exe" "$here/sc_test.c"

export WINEPREFIX="$work/prefix"
WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" "$root/bin/wine" wineboot -i >/dev/null 2>&1
"$root/bin/wineserver" -w
c="$WINEPREFIX/drive_c"
steam="$c/Program Files (x86)/Steam"
mkdir -p "$steam"
for f in steamclient64.dll steamclient.dll tier0_s64.dll vstdlib_s64.dll tier0_s.dll vstdlib_s.dll \
  lsteamclient.dll steam.exe; do
  cp "$bridge/$f" "$steam/$f"
done
cp "$bridge/aarch64-unix/lsteamclient.so" "$steam/lsteamclient.so"
cp "$bridge/i386-windows/lsteamclient.dll" "$c/windows/syswow64/lsteamclient.dll"
cp "$work/sc_test64.exe" "$work/sc_test32.exe" "$c/"

export WINEDLLPATH="$steam"
export WINEDLLOVERRIDES="mscoree,mshtml=;steamclient=n;steamclient64=n;lsteamclient=b"
export STEAM_COMPAT_CLIENT_INSTALL_PATH="$fake" SteamAppId=480 SteamGameId=480
export FEX_HARDWARE_TSO=1 WINEMSYNC=1 WINEDEBUG=-all
limit=""
command -v timeout >/dev/null && limit="timeout 120"

failed=0
for bits in 64 32; do
  for how in direct steam.exe; do
    rm -f "$c/sc_result$bits.txt"
    if [ "$how" = direct ]; then
      $limit "$root/bin/wine" "C:\\sc_test$bits.exe" >>"$work/smoke.log" 2>&1 || true
    else
      $limit "$root/bin/wine" "C:\\Program Files (x86)\\Steam\\steam.exe" "C:\\sc_test$bits.exe" \
        >>"$work/smoke.log" 2>&1 || true
    fi
    "$root/bin/wineserver" -k 2>/dev/null || true
    result=$(cat "$c/sc_result$bits.txt" 2>/dev/null || echo "FAIL no result")
    echo "$bits-bit $how: $result"
    case $result in PASS*) ;; *) failed=1 ;; esac
  done
done
echo "log: $work/smoke.log"
exit $failed
