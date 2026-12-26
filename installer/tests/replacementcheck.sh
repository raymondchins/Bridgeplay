#!/bin/bash
set -euo pipefail

export root="$1"
repo="$2"
# All three curl downloads must time out on a stall without capping a moving transfer.
# --retry-max-time counts from the first attempt, so a late stall would not be retried.
flags='--retry 3 --connect-timeout 20 --speed-limit 1 --speed-time 60'
native=$(tr -d '",' < "$repo/app/Sources/BridgeplayInstallerCore/ComponentsPlacement.swift" | tr '\n' ' ' | tr -s ' ')
[[ "$native" == *"$flags"* && "$native" != *max-time* ]] || exit 1 # bash 3.2 set -e ignores [[ ]]
[ "$(grep -cF -- "curl -fL $flags -o" "$repo/installer/Install.command")" = 2 ]
export replace_helper="$root/replace-tree"
export noninteractive=1
export migrate_later=0
export app_requirement='=identifier "com.bridgeplay.Bridgeplay"'
# Use the installer functions with explicit fixture paths. Never run its top-level entry.
eval "$(sed -n '/^merge_mappings() {/,/^# Valve/{ /^# Valve/!p; }' "$repo/installer/Install.command")"
# Record a Setup Assistant reset in the fixture instead of writing real preferences.
defaults() { if [ "${1:-}" = delete ]; then : > "$root/setup-reset"; fi; }
pgrep() { return 1; }
export -f defaults pgrep

(
    # A fixture process with the same executable name and real argv.
    printf '%s\n' '#include <unistd.h>
int main(void) { alarm(10); write(1, "ready\n", 6); pause(); }' | xcrun clang -x c - -o "$root/BridgeplayApp"
    mkfifo "$root/ready"
    # shellcheck disable=SC2329 # called by verify_app
    pgrep() { echo "$child"; }
    # shellcheck disable=SC2329
    check_app_path() { :; }
    # shellcheck disable=SC2329
    codesign() { :; }
    check_process() {
        local expected="$1" blocked=0
        shift
        "$root/BridgeplayApp" "$@" > "$root/ready" &
        child=$!
        trap 'kill "$child" 2>/dev/null || true' EXIT
        read -r _ < "$root/ready"
        verify_app "$root" || blocked=1
        kill "$child"
        wait "$child" 2>/dev/null || true
        trap - EXIT
        "$replace_helper" idle "$child" # one that has exited since pgrep
        [ "$blocked" = "$expected" ]
    }
    check_process 0 --background-check
    check_process 1
    check_process 1 --background-check extra
    check_process 1 --background-check ''
    check_process 1 --install-into-steam
    check_process 1 '--background-check extra'
    # An app that was replaced under its background check no longer blocks.
    "$root/BridgeplayApp" --background-check > "$root/ready" &
    child=$!
    read -r _ < "$root/ready"
    rm "$root/BridgeplayApp"
    verify_app "$root"
    kill "$child"
)

# Kill only the helper's commit at the checkpoint, never system commands such as mkdir.
crash_replace() {
    if [ "$1" = commit ]; then
        DYLD_INSERT_LIBRARIES="$root/kill-swap.dylib" "$root/replace-tree" "$@"
    else
        "$root/replace-tree" "$@"
    fi
}

here="$root/zip"
support="$root/home/Library/Application Support/bridgeplay"
export caches="$root/home/Library/Caches/bridgeplay"
export applications="$root/home/Applications"
command mkdir -p "$applications/Steam.app"
command mkdir -p "$here/gptk" "$here/cache" "$here/config" "$support/.installer"
command mkdir -p "$here/gptk/external/D3DMetal.framework" "$here/gptk/wine/x86_64-windows"
printf 'fixture\n' | tee "$here/gptk/License.rtf" "$here/gptk/external/D3DMetal.framework/D3DMetal" \
    > "$here/gptk/external/libd3dshared.dylib"
for dll in d3d10 d3d11 d3d12 dxgi; do
    { printf '%064d' 0; printf 'Wine builtin DLL\0'; } > "$here/gptk/wine/x86_64-windows/$dll.dll"
done
printf 'new\n' > "$here/gptk/version"
printf 'mapping\n' > "$here/config/gamecontrollerdb.txt"
pending="$support/.installer/components-pending"
target="$support/gptk"
txn="$support/.gptk.replace-$(id -u)"

# crash_components POINT CHECKPOINT: place_components with the commit killed there.
crash_components() {
    if (BRIDGEPLAY_TEST_SWAP_POINT="$1" BRIDGEPLAY_TEST_SWAP_TARGET="$2" \
        replace_helper=crash_replace place_components); then
        exit 1
    fi
}

for step in "before $txn/journal" "after $txn/journal" "before $target" "after $target"; do
    command mkdir -p "$target"
    printf 'old\n' > "$target/version"
    crash_components "${step%% *}" "${step#* }"
    [ -f "$pending" ]
    if [ "$step" = "after $target" ]; then grep -qx new "$target/version"; else grep -qx old "$target/version"; fi
    if [ "$step" = "before $txn/journal" ]; then
        # Nothing was journaled, so only a package with a toolkit replaces it.
        run_locked "$support/.installer/components.lock" place_components
    else
        # The journal alone finishes it, even from a package without a toolkit.
        mv "$here/gptk" "$here/gptk-unused"
        run_locked "$support/.installer/components.lock" recover_components
        grep -qx new "$target/version"
        [ -f "$pending" ]
        [ ! -e "$txn" ]
        run_locked "$support/.installer/components.lock" place_components
        mv "$here/gptk-unused" "$here/gptk"
    fi
    grep -qx new "$target/version"
    [ ! -e "$pending" ]
    [ ! -e "$txn" ]
    label=${step/$txn/T}
    printf 'PASS shell toolkit crash %s and retry\n' "${label/$target/gptk}"
done

mv "$here/gptk/external/libd3dshared.dylib" "$here/dylib-held"
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
grep -qx new "$target/version"
[ ! -e "$txn" ]
mv "$here/dylib-held" "$here/gptk/external/libd3dshared.dylib"
printf 'PASS incomplete toolkit leaves the installed copy intact\n'

# Bridgeplay imported a toolkit after the stop, so the journaled replacement is superseded.
printf 'staged\n' > "$here/gptk/version"
crash_components before "$target"
rm -rf "$target"
command mkdir "$target"
printf 'imported\n' > "$target/version"
mv "$here/gptk" "$here/gptk-unused"
run_locked "$support/.installer/components.lock" place_components
mv "$here/gptk-unused" "$here/gptk"
grep -qx imported "$target/version"
[ ! -e "$txn" ]
[ ! -e "$pending" ]
printf 'PASS shell retry keeps a toolkit imported after the interruption\n'

# An older package journaled its toolkit and stopped; this retry carries a newer one.
crash_components before "$target"
printf 'newer\n' > "$here/gptk/version"
run_locked "$support/.installer/components.lock" place_components
grep -qx newer "$target/version"
[ ! -e "$txn" ]
[ ! -e "$pending" ]
printf 'new\n' > "$here/gptk/version"
printf 'PASS shell retry from a newer package places its own toolkit\n'

mv "$here/gptk" "$here/gptk-unused"
mv "$here/cache" "$here/cache-unused"
rm -f "$root/setup-reset"
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
[ -f "$pending" ]
[ -e "$root/setup-reset" ]
mv "$here/cache-unused" "$here/cache"
mv "$here/gptk-unused" "$here/gptk"
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
printf 'PASS shell engine-copy failure stays pending and resets the Setup Assistant first\n'

here="$root/fixtures/source-35"
mkdir "$root/applications"
target="$root/applications/Bridgeplay.app"
app_txn="$root/applications/.Bridgeplay.app.replace-$(id -u)"
backup="$root/applications/.Bridgeplay.app.previous"
(
    cp -R "$here/Bridgeplay.app" "$target"
    plist="$target/Contents/Info.plist"
    edit() {
        /usr/libexec/PlistBuddy "$@" "$plist"
        codesign --force --sign - "$target" 2>/dev/null
    }
    # shellcheck disable=SC2329 # called by publish_app
    replace() { :; }
    publish_app "$here/Bridgeplay.app" "$target"
    edit -c 'Set :CFBundleVersion 36'
    if (publish_app "$here/Bridgeplay.app" "$target"); then echo 'accepted downgrade'; exit 1; fi
    chmod -x "$target/Contents/MacOS/BridgeplayApp"
    publish_app "$here/Bridgeplay.app" "$target"
    chmod +x "$target/Contents/MacOS/BridgeplayApp"
    printf 'damaged\n' >> "$target/Contents/MacOS/BridgeplayApp"
    publish_app "$here/Bridgeplay.app" "$target"
    cp "$here/Bridgeplay.app/Contents/MacOS/BridgeplayApp" "$target/Contents/MacOS/BridgeplayApp"
    edit -c 'Set :CFBundleVersion unknown'
    publish_app "$here/Bridgeplay.app" "$target"
    edit -c 'Set :CFBundleVersion 34' -c 'Set :BridgeplayChannel beta'
    if (publish_app "$here/Bridgeplay.app" "$target"); then echo 'lost beta'; exit 1; fi
    appcast="$root/appcast.xml"
    sed 's/81-85,87/32-34/' "$repo/installer/tests/fixtures/appcast/signed-betas-list.xml" > "$appcast"
    publish_app "$here/Bridgeplay.app" "$target"
    edit -c 'Set :CFBundleVersion 31'
    if (publish_app "$here/Bridgeplay.app" "$target"); then echo 'accepted excluded beta'; exit 1; fi
    edit -c 'Set :CFBundleVersion 34'
    sed -i '' 's/32-34/32-34,broken/' "$appcast"
    if (publish_app "$here/Bridgeplay.app" "$target"); then echo 'accepted malformed list'; exit 1; fi
    rm -rf "$target"
)
for point in before after; do
    mkdir -p "$target/Contents"
    # The old bundle has recognizable identity but its executable is missing.
    cp "$here/Bridgeplay.app/Contents/Info.plist" "$target/Contents"
    if BRIDGEPLAY_TEST_SWAP_POINT="$point" BRIDGEPLAY_TEST_SWAP_TARGET="$target" \
        replace_helper=crash_replace publish_app "$here/Bridgeplay.app" "$target"; then
        exit 1
    fi
    if [ "$point" = before ]; then [ ! -d "$target/Contents/MacOS" ]; else codesign --verify --strict "$target"; fi
    [ -f "$app_txn/journal" ]
    # Recovery alone finishes the journaled replacement.
    run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
    codesign --verify --strict "$target"
    [ ! -e "$app_txn" ]
    rm -rf "$target"
    printf 'PASS shell app crash %s publication, recovered from the journal\n' "$point"
done

mkdir -p "$target/Contents"
printf 'unknown\n' > "$target/Contents/user-file"
if run_locked "$root/applications/.Bridgeplay.app.install.lock" publish_app "$here/Bridgeplay.app" "$target"; then
    exit 1
fi
grep -qx unknown "$target/Contents/user-file"
rm -rf "$target"
printf 'PASS shell preserves a plist-less tree and asks the user to move it aside\n'

# The native installer's previous release covers a missing app, but only when it verifies.
mkdir -p "$backup/Contents"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$backup/Contents"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
[ ! -e "$target" ]
[ -f "$backup/Contents/Info.plist" ]
rm -rf "$backup"
cp -R "$here/Bridgeplay.app" "$backup"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
codesign --verify --strict "$target"
[ ! -e "$backup" ]
rm -rf "$target"
printf 'PASS shell restores only a verified previous app when the app is missing\n'

# The pending marker, the Setup Assistant reset and the app publication happen under the
# components lock. The stub replaces publish_app only for this check.
lock_check() {
    local here="$root/zip" original status=0
    original=$(declare -f publish_app)
    # shellcheck disable=SC2329 # exported to the fixture shell
    publish_app() {
        [ -f "$support/.installer/components-pending" ] && [ -e "$root/setup-reset" ] &&
            ! "$replace_helper" lock "$support/.installer/components.lock" /usr/bin/true 2>/dev/null
    }
    run_locked "$support/.installer/components.lock" install_components "$root/unused.app" "$target" || status=1
    eval "$original"
    return "$status"
}
rm -f "$pending" "$root/setup-reset"
lock_check
[ ! -e "$pending" ]
printf 'PASS shell holds the components lock from the pending marker and reset through app publication\n'

# A copy process dies part way. Retry must still see Steam as absent.
export steam_requirement="$app_requirement"
steam="$root/applications/Steam.app"
steam_txn="$root/applications/.Steam.app.replace-$(id -u)"
# shellcheck disable=SC2329 # exported to the fixture shell
ditto() {
    mkdir -p "$2/Contents"
    cp "$1/Contents/Info.plist" "$2/Contents"
    kill -KILL "$$"
}
export -f ditto
if run_locked "$root/applications/.Steam.app.install.lock" publish_steam "$here/Bridgeplay.app" "$steam"; then
    exit 1
fi
unset -f ditto
[ ! -e "$steam" ]
[ -f "$steam_txn/new/Contents/Info.plist" ]
run_locked "$root/applications/.Steam.app.install.lock" publish_steam "$here/Bridgeplay.app" "$steam"
codesign --verify --strict "$steam"
[ ! -e "$steam_txn" ]
printf 'PASS shell Steam copy interruption leaves destination absent until verified retry\n'

# A second installer finishes between the initial check and commit.
mv "$steam" "$root/concurrent-steam"
# shellcheck disable=SC2329 # exported to the fixture shell
ditto() {
    command ditto "$@" && mv "$root/concurrent-steam" "$root/applications/Steam.app"
}
export -f ditto
original=$(stat -f %i "$root/concurrent-steam")
run_locked "$root/applications/.Steam.app.install.lock" publish_steam "$here/Bridgeplay.app" "$steam"
unset -f ditto
[ "$(stat -f %i "$steam")" = "$original" ]
[ ! -e "$steam_txn" ]
printf 'PASS shell keeps a concurrent Steam install and continues setup\n'

export steam_source="$here/Bridgeplay.app"
here="$root/zip"
rm -r "$applications/Steam.app"
install_steam() { publish_steam "$steam_source" "$applications/Steam.app"; }
crash_components after "$applications/Steam.app"
codesign --verify --strict "$applications/Steam.app"
[ -f "$applications/.Steam.app.replace-$(id -u)/journal" ]
run_locked "$support/.installer/components.lock" recover_components
[ ! -e "$applications/.Steam.app.replace-$(id -u)" ]
[ -f "$pending" ]
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
[ ! -e "$applications/.Steam.app.replace-$(id -u)" ]
printf 'PASS shell interrupted Steam publication leaves component setup pending\n'

mv "$here/config/gamecontrollerdb.txt" "$here/config/missing"
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
[ -f "$pending" ]
mv "$here/config/missing" "$here/config/gamecontrollerdb.txt"
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
printf 'PASS shell failed mappings merge remains pending until retry\n'
