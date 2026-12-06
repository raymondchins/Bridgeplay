#!/bin/bash
set -euo pipefail

export root="$1"
repo="$2"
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

# Inject only into the arm64 fixture helper, never into system commands such as mkdir.
crash_replace() {
    if [ "${3:-}" = "$BRIDGEPLAY_TEST_SWAP_TARGET" ]; then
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

for point in before after; do
    mkdir -p "$target"
    printf 'old\n' > "$target/version"
    if (BRIDGEPLAY_TEST_SWAP_POINT="$point" BRIDGEPLAY_TEST_SWAP_TARGET="$target" \
        replace_helper=crash_replace place_components); then
        exit 1
    fi
    [ -d "$support/.gptk.swap" ]
    expected=old
    if [ "$point" = after ]; then expected=new; fi
    [ "$(cat "$target/version")" = "$expected" ]
    if [ "$point" = after ]; then
        grep -qx old "$support/.gptk.swap/payload/version"

    fi

    mv "$here/gptk" "$here/gptk-unused"
    run_locked "$support/.installer/components.lock" place_components
    mv "$here/gptk-unused" "$here/gptk"
    [ "$(cat "$target/version")" = new ]
    [ ! -e "$pending" ]
    [ ! -e "$support/.gptk.swap" ]
    printf 'PASS shell toolkit crash %s publication and retry\n' "$point"
done

mv "$here/gptk/external/libd3dshared.dylib" "$here/dylib-held"
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
[ "$(cat "$target/version")" = new ]
[ ! -e "$support/.gptk.swap" ]
mv "$here/dylib-held" "$here/gptk/external/libd3dshared.dylib"
printf 'PASS incomplete toolkit leaves the installed copy intact\n'

# The swap finished, then Bridgeplay imported a toolkit: no inode matches the witness.
command mkdir -p "$support/.gptk.swap/payload"
printf 'old\n' > "$support/.gptk.swap/payload/version"
printf '1\n' > "$support/.gptk.swap/incoming-inode"
printf 'imported\n' > "$target/version"
# Bridgeplay's import copies the licence only when it can.
rm "$target/License.rtf"
mv "$here/gptk" "$here/gptk-unused"
run_locked "$support/.installer/components.lock" place_components
mv "$here/gptk-unused" "$here/gptk"
grep -qx imported "$target/version"
[ ! -e "$support/.gptk.swap" ]
[ ! -e "$pending" ]
printf 'PASS shell retry keeps a toolkit imported after the swap\n'

# An older package staged its toolkit and stopped; this retry carries a newer one.
command mkdir "$support/.gptk.swap"
cp -R "$here/gptk" "$support/.gptk.swap/payload"
printf 'staged\n' > "$support/.gptk.swap/payload/version"
stat -f %i "$support/.gptk.swap/payload" > "$support/.gptk.swap/incoming-inode"
printf 'newer\n' > "$here/gptk/version"
run_locked "$support/.installer/components.lock" place_components
grep -qx newer "$target/version"
[ ! -e "$support/.gptk.swap" ]
[ ! -e "$pending" ]
printf 'new\n' > "$here/gptk/version"
printf 'PASS shell retry from a newer package places its own toolkit\n'

rm -rf "$support/.gptk.prepare"
command mkdir "$support/.gptk.prepare"
# shellcheck disable=SC2329 # exported to the fixture shell
mkdir() {
    if [ "${*: -1}" = "$support/.gptk.prepare" ]; then kill -KILL "$$"; fi
    /bin/mkdir "$@"
}
export -f mkdir
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
unset -f mkdir
[ ! -e "$support/.gptk.prepare" ]
[ -f "$pending" ]
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
printf 'PASS shell second interruption after preparing-stage cleanup keeps setup pending\n'

mv "$here/gptk" "$here/gptk-unused"
mv "$here/cache" "$here/cache-unused"
rm -f "$root/setup-reset"
if run_locked "$support/.installer/components.lock" place_components; then exit 1; fi
[ -f "$pending" ]
[ -e "$root/setup-reset" ]
mv "$here/cache-unused" "$here/cache"
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
printf 'PASS shell engine-copy failure with no bundled toolkit stays pending until retry\n'
printf 'PASS shell resets the Setup Assistant before a failed copy\n'

here="$root/fixtures/source-35"
mkdir "$root/applications"
target="$root/applications/Bridgeplay.app"
for point in before after; do
    mkdir -p "$target/Contents"
    # The old bundle has recognizable identity but its executable is missing.
    cp "$here/Bridgeplay.app/Contents/Info.plist" "$target/Contents"
    if BRIDGEPLAY_TEST_SWAP_POINT="$point" BRIDGEPLAY_TEST_SWAP_TARGET="$target" \
        replace_helper=crash_replace publish_app "$here/Bridgeplay.app" "$target"; then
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
rm -rf "$target"

native="$root/applications/.Bridgeplay.app.native-swap-$(id -u)/payload/Bridgeplay.app"
mkdir -p "$native/Contents"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$native/Contents"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
[ ! -e "$target" ]
rm -rf "$native"
cp -R "$here/Bridgeplay.app" "$native"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
codesign --verify --strict "$target"
rm -rf "$target" "${native%/payload/*}"
printf 'PASS shell recovery publishes a verified app the native installer staged\n'

# The helper moved the live app aside without RENAME_SWAP, beside an unverified old backup.
backup="$root/applications/.Bridgeplay.app.previous"
swap="$root/applications/.Bridgeplay.app.shell-swap-$(id -u)"
mkdir -p "$backup/Contents" "$swap"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$backup/Contents"
cp -R "$here/Bridgeplay.app" "$swap/payload"
cp -R "$here/Bridgeplay.app" "$swap/previous"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
codesign --verify --strict "$target"
[ -f "$backup/Contents/Info.plist" ]
[ ! -e "$swap" ]
rm -rf "$target" "$backup"
printf 'PASS shell recovery skips an unverified backup for its verified payload\n'

# A stop between the fallback renames: prefer the staged update, then the app moved aside,
# over an older verified backup.
for broken in 0 1; do
    cp -R "$here/Bridgeplay.app" "$backup"
    mkdir -p "$swap"
    cp -R "$here/Bridgeplay.app" "$swap/payload"
    cp -R "$here/Bridgeplay.app" "$swap/previous"
    if [ "$broken" = 1 ]; then printf 'changed\n' > "$swap/payload/Contents/Resources-extra"; fi
    expected=$(stat -f %i "$swap/payload")
    if [ "$broken" = 1 ]; then expected=$(stat -f %i "$swap/previous"); fi
    run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
    [ "$(stat -f %i "$target")" = "$expected" ]
    codesign --verify --strict "$backup"
    rm -rf "$target" "$backup"
done
printf 'PASS shell recovery prefers the newest verified copy over an older backup\n'

# Neither copy verifies: the app moved aside was live before, so it goes back unverified.
mkdir -p "$swap/payload/Contents" "$swap/previous/Contents"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$swap/payload/Contents"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$swap/previous/Contents"
printf 'local\n' > "$swap/previous/Contents/local-build"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
grep -qx local "$target/Contents/local-build"
[ ! -e "$swap" ]
rm -rf "$target"
printf 'PASS shell recovery puts back its unverified previous app when nothing verifies\n'

replaced="$root/applications/.Bridgeplay.app.native-swap-$(id -u)/replaced"
mkdir -p "$replaced/Contents"
cp "$here/Bridgeplay.app/Contents/Info.plist" "$replaced/Contents"
printf 'local\n' > "$replaced/Contents/local-build"
run_locked "$root/applications/.Bridgeplay.app.install.lock" recover_app "$target"
grep -qx local "$target/Contents/local-build"
rm -rf "$target" "${replaced%/replaced}"
printf 'PASS shell recovery puts back the app the native installer moved aside\n'

# The pending marker and the app publication happen under the components lock.
# The stub replaces publish_app only for this check, and the zip source stays local.
lock_check() {
    local here="$root/zip" original status=0
    original=$(declare -f publish_app)
    # shellcheck disable=SC2329 # exported to the fixture shell
    publish_app() {
        [ -f "$support/.installer/components-pending" ] &&
            ! "$replace_helper" lock "$support/.installer/components.lock" /usr/bin/true 2>/dev/null
    }
    run_locked "$support/.installer/components.lock" install_components "$root/unused.app" "$target" || status=1
    eval "$original"
    return "$status"
}
rm -f "$pending"
lock_check
[ ! -e "$pending" ]
printf 'PASS shell holds the components lock from the pending marker through app publication\n'

# A copy process dies after creating a partial payload. Retry must still see Steam as absent.
export steam_requirement="$app_requirement"
steam="$root/applications/Steam.app"
steam_stage="$root/applications/.Steam.app.prepare-$(id -u)"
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
[ -f "$steam_stage/payload/Contents/Info.plist" ]
run_locked "$root/applications/.Steam.app.install.lock" publish_steam "$here/Bridgeplay.app" "$steam"
codesign --verify --strict "$steam"
[ ! -e "$steam_stage" ]
printf 'PASS shell Steam copy interruption leaves destination absent until verified retry\n'

export steam_source="$here/Bridgeplay.app"
here="$root/zip"
rm -r "$applications/Steam.app"
install_steam() { publish_steam "$steam_source" "$applications/Steam.app"; }
if (BRIDGEPLAY_TEST_SWAP_POINT=after BRIDGEPLAY_TEST_SWAP_TARGET="$applications/Steam.app" \
    replace_helper=crash_replace place_components); then
    exit 1
fi
codesign --verify --strict "$applications/Steam.app"
[ -d "$applications/.Steam.app.prepare-$(id -u)" ]
[ -f "$pending" ]
run_locked "$support/.installer/components.lock" place_components
[ ! -e "$pending" ]
[ ! -e "$applications/.Steam.app.prepare-$(id -u)" ]
printf 'PASS shell interrupted Steam publication leaves component setup pending\n'
