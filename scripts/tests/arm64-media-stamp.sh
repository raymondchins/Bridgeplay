#!/bin/bash
set -euo pipefail

# Load only the stamp helpers so the test never downloads or builds anything.
eval "$(sed -n '/^pin() /p; /^stamp_of() {$/,/^mark() /p' "$(dirname "$0")/../build-arm64-media.sh")"
SYS=$(mktemp -d)
trap 'rm -rf "$SYS"' EXIT
export BUILD=$SYS
export MACOSX_DEPLOYMENT_TARGET=27.0
PINS='glib|1|url|glib-sha
libffi|1|url|ffi-sha
pcre2|1|url|pcre-sha
meson|1|url|meson-sha
gstreamer|1|url|gst-sha
proxy-libintl|1|url|old-sha'
mark libffi
mark pcre2
glib=$(stamp_of glib -Dtests=false)
ffi=$(stamp_of libffi)
PINS=${PINS/old-sha/new-sha}
[[ $(stamp_of glib -Dtests=false) != "$glib" ]] || { echo "GLib ignored proxy-libintl change" >&2; exit 1; }
[[ $(stamp_of libffi) == "$ffi" ]] || { echo "Unrelated libffi stamp changed" >&2; exit 1; }
for dep in libffi pcre2; do
  mark glib
  mark gstreamer
  built glib && built gstreamer || exit 1
  PINS=${PINS/${dep}|1|url|/${dep}|1|url|new-}
  mark "$dep"
  if built glib; then echo "GLib ignored $dep change" >&2; exit 1; fi
  mark glib
  if built gstreamer; then echo "GStreamer ignored GLib change" >&2; exit 1; fi
done
for component in gstreamer libogg libvorbis orc ffmpeg gst-plugins-base gst-plugins-good gst-libav; do
  mark "$component"
  built "$component" || exit 1
done
mark ffmpeg --changed-option
if built gst-libav; then echo "gst-libav ignored FFmpeg change" >&2; exit 1; fi
built gst-plugins-good || { echo "FFmpeg invalidated unrelated plugins" >&2; exit 1; }
mark libogg --changed-option
mark libvorbis
if built gst-plugins-base; then echo "Base plugins ignored Ogg change" >&2; exit 1; fi
mark gst-plugins-base
if built gst-plugins-good; then echo "Plugins ignored base change" >&2; exit 1; fi

# A build helper may load these libraries before the final engine signing pass.
eval "$(sed -n '/^rpath_ids() {$/,/^}$/p' "$(dirname "$0")/../build-arm64-media.sh")"
unset MACOSX_DEPLOYMENT_TARGET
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
