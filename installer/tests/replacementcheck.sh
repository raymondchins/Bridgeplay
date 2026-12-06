#!/bin/bash
set -euo pipefail

root="$1"
repo="$2"
export replace_helper="$root/replace-tree"
export noninteractive=1
export migrate_later=0
export app_requirement='=identifier "com.bridgeplay.Bridgeplay"'
# Use the installer functions with explicit fixture paths. Never run its top-level entry.
eval "$(sed -n '/^merge_mappings() {/,/^# Valve/{ /^# Valve/!p; }; /^place_components() {/,/^}/p' "$repo/installer/Install.command")"
defaults() { :; }
pgrep() { return 1; }
export -f defaults pgrep

here="$root/zip"
support="$root/home/Library/Application Support/bridgeplay"
export caches="$root/home/Library/Caches/bridgeplay"
mkdir -p "$here/gptk" "$here/cache" "$here/config" "$support/.installer"
printf 'new\n' > "$here/gptk/version"
printf 'mapping\n' > "$here/config/gamecontrollerdb.txt"
pending="$support/.installer/components-pending"
target="$support/gptk"

for point in before after; do
    mkdir -p "$target"
    printf 'old\n' > "$target/version"
    if (export BRIDGEPLAY_TEST_SWAP_POINT="$point" BRIDGEPLAY_TEST_SWAP_TARGET="$target"
        export DYLD_INSERT_LIBRARIES="$root/kill-swap.dylib"
        place_components); then
        exit 1
    fi
    [ -f "$pending" ]
    expected=old
    if [ "$point" = after ]; then expected=new; fi
    [ "$(cat "$target/version")" = "$expected" ]
    if [ "$point" = after ]; then
        grep -qx old "$support/.gptk.swap/payload/version"
        mv "$here/gptk" "$here/gptk-unused"
    fi

    run_locked "$support/.installer/components.lock" place_components
    [ "$(cat "$target/version")" = new ]
    [ ! -e "$pending" ]
    [ ! -e "$support/.gptk.swap" ]
    printf 'PASS shell toolkit crash %s publication and retry\n' "$point"
done

here="$root/fixtures/source-35"
mkdir "$root/applications"
target="$root/applications/Bridgeplay.app"
for point in before after; do
    mkdir -p "$target/Contents"
    # The old bundle has recognizable identity but its executable is missing.
    cp "$here/Bridgeplay.app/Contents/Info.plist" "$target/Contents"
    if BRIDGEPLAY_TEST_SWAP_POINT="$point" BRIDGEPLAY_TEST_SWAP_TARGET="$target" \
        DYLD_INSERT_LIBRARIES="$root/kill-swap.dylib" publish_app "$here/Bridgeplay.app" "$target"; then
        exit 1
    fi
    if [ "$point" = before ]; then
        [ ! -d "$target/Contents/MacOS" ]
    else
        codesign --verify --strict "$target"
    fi
    run_locked "$root/applications/.Bridgeplay.app.install.lock" publish_app "$here/Bridgeplay.app" "$target"
    codesign --verify --strict "$target"
    [ ! -e "$root/applications/.Bridgeplay.app.shell-swap-$(id -u)" ]
    rm -rf "$target"
    printf 'PASS shell app crash %s publication and retry over an incomplete app\n' "$point"
done

mkdir -p "$target/Contents"
printf 'unknown\n' > "$target/Contents/user-file"
if run_locked "$root/applications/.Bridgeplay.app.install.lock" publish_app "$here/Bridgeplay.app" "$target"; then
    exit 1
fi
grep -qx unknown "$target/Contents/user-file"
printf 'PASS shell preserves a plist-less tree and asks the user to move it aside\n'
