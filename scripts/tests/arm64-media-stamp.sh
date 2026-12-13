#!/bin/bash
set -euo pipefail

# Load only the stamp helpers so the test never downloads or builds anything.
eval "$(sed -n '/^pin() /p; /^stamp_of() {$/,/^}$/p' "$(dirname "$0")/../build-arm64-media.sh")"
export MACOSX_DEPLOYMENT_TARGET=27.0
PINS='glib|1|url|glib-sha
libffi|1|url|ffi-sha
proxy-libintl|1|url|old-sha'
glib=$(stamp_of glib -Dtests=false)
ffi=$(stamp_of libffi)
PINS=${PINS/old-sha/new-sha}
[[ $(stamp_of glib -Dtests=false) != "$glib" ]] || { echo "GLib ignored proxy-libintl change" >&2; exit 1; }
[[ $(stamp_of libffi) == "$ffi" ]] || { echo "Unrelated libffi stamp changed" >&2; exit 1; }

# A build helper may load these libraries before the final engine signing pass.
eval "$(sed -n '/^rpath_ids() {$/,/^}$/p' "$(dirname "$0")/../build-arm64-media.sh")"
unset MACOSX_DEPLOYMENT_TARGET
SYS=$(mktemp -d)
trap 'rm -rf "$SYS"' EXIT
PREFIX=/opt/bridgeplay-media
mkdir "$SYS/lib"
base=$SYS/lib/libbase.dylib
client=$SYS/lib/libclient.dylib
echo 'int base(void) { return 1; }' | clang -dynamiclib -x c - -o "$base" -install_name "$PREFIX/lib/libbase.dylib"
echo 'extern int base(void); int client(void) { return base(); }' |
  clang -dynamiclib -x c - -x none "$base" -o "$client" -install_name @rpath/libclient.dylib
codesign --force --sign - --identifier org.bridgeplay.base "$base"
codesign --force --sign - --identifier org.bridgeplay.client "$client"
rpath_ids
otool -D "$base" | grep -Fx '@rpath/libbase.dylib'
otool -L "$client" | grep -F '@rpath/libbase.dylib'
codesign --verify --strict "$base"
codesign --verify --strict "$client"
