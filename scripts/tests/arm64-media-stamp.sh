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
