#!/bin/bash
set -eu

work=$(command mktemp -d "${TMPDIR:-/tmp}/bridgeplay-replacement.XXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
sed -n '/^replace_tree() {/,/^# Valve/{ /^# Valve/!p; }' "${1:-installer/Install.command}" > "$work/block.sh"
# shellcheck disable=SC1091
. "$work/block.sh"
xcrun clang -Wall -Wextra -Werror installer/replace-tree.c -o "$work/replace-tree"
export replace_helper="$work/replace-tree"
export app_tmp="" app_requirement='=identifier "com.bridgeplay.Bridgeplay"' steam_requirement=""
export executable=Contents/MacOS/BridgeplayApp

source="$work/new source.app"
old="$work/old source.app"
target="$work/Fake Applications/Bridgeplay.app"
make_app() {
    mkdir -p "$1/Contents/MacOS" "$1/Contents/Resources"
    cp /usr/bin/true "$1/$executable"
    printf '%s' "$2" > "$1/Contents/Resources/$2 only"
    ln -s "../MacOS/BridgeplayApp" "$1/Contents/Resources/link"
    chmod +x "$1/$executable"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.bridgeplay.Bridgeplay' \
        -c 'Add :CFBundleExecutable string BridgeplayApp' "$1/Contents/Info.plist" >/dev/null
    /usr/bin/codesign --force --deep --sign - "$1"
}
make_app "$source" new
make_app "$old" old
command mkdir -p "${target%/*}"
command ditto "$old" "$target"

checkpoint() {
    if [ "${mode:-}" = "$1" ]; then kill -KILL "$$"; fi
}
mkdir() {
    command mkdir "$@" || return 1
    case "$*" in */.BridgeplayStage-*/payload) checkpoint stage ;; esac
}
ditto() {
    mkdir -p "$2"
    if [ "${mode:-}" = partial-copy ]; then
        printf partial > "$2/incomplete"
        checkpoint partial-copy
    fi
    case "${mode:-}" in
        partial) return 1 ;;
        corrupt) command ditto "$@" && printf 'bad' > "$2/$executable" ;;
        permissions) command ditto "$@" && chmod -x "$2/$executable" ;;
        *) command ditto "$@" && checkpoint copied ;;
    esac
}
export real_helper="$replace_helper"
cat > "$work/publish-wrapper" <<'WRAPPER'
#!/bin/bash
case "$1:$3" in
    clone:*/backup)
        if [ "$mode" = backup-copied ]; then
            "$real_helper" "$@" || /usr/bin/ditto "$2" "$3" || exit
            kill -KILL "$PPID"
            exit
        fi ;;
    publish:*/.Bridgeplay.app.previous)
        if [ "$mode" = backup-published ]; then
            "$real_helper" "$@" || exit
            kill -KILL "$PPID"
            exit
        fi ;;
    publish:*/Bridgeplay.app)
        case "$mode" in
            checked) kill -KILL "$PPID"; exit ;;
            publish-fails) exit 1 ;;
            published)
                "$real_helper" "$@" || exit
                kill -KILL "$PPID"
                exit ;;
        esac ;;
esac
exec "$real_helper" "$@"
WRAPPER
chmod +x "$work/publish-wrapper"
replace_helper="$work/publish-wrapper"
rm() {
    case "$*" in
        *install.??????|*/.BridgeplayStage-*) checkpoint cleanup ;;
    esac
    command rm "$@"
}
pgrep() {
    if [ "${mode:-}" = relaunch ]; then return 0; fi
    return 1
}
export -f checkpoint mkdir ditto rm pgrep

same_tree() {
    local changes
    changes=$(/usr/bin/rsync -rlpnci --delete "$1/" "$2/")
    [ -d "$2" ] && [ -z "$changes" ]
}
clean() {
    local entries
    entries=$(find "${target%/*}" -maxdepth 1 -name '.BridgeplayStage-*')
    [ -z "$entries" ]
}

for mode in partial corrupt permissions publish-fails; do
    export mode
    if replace_tree "$source" "$target" verify_app; then exit 1; fi
    same_tree "$old" "$target"
    clean
    echo "PASS $mode"
done

mode=relaunch
if replace_tree "$source" "$target" verify_app; then echo "FAIL published while Bridgeplay was running" >&2; exit 1; fi
same_tree "$old" "$target"
clean
echo "PASS refuse publication after Bridgeplay relaunches during staging"

backup="${target%/*}/.Bridgeplay.app.previous"
for point in stage partial-copy copied backup-copied backup-published checked published cleanup; do
    rm -rf "$backup"
    command ditto "$source" "$backup"
    export mode="$point"
    rc=0
    replace_tree "$source" "$target" verify_app || rc=$?
    [ "$rc" = 137 ]
    expected="$old"
    if [ "$point" = published ] || [ "$point" = cleanup ]; then expected="$source"; fi
    same_tree "$expected" "$target"
    /usr/bin/codesign --verify --strict --deep "$backup"
    mode=success
    replace_tree "$source" "$target" verify_app
    same_tree "$source" "$target"
    clean
    replace_tree "$source" "$target" verify_app
    same_tree "$source" "$target"
    clean
    same_tree "$old" "$backup"
    rm -rf "$target" "$backup"
    command ditto "$old" "$target"
    echo "PASS SIGKILL after $point, recovery and idempotent rerun"
done

# The fixture cannot carry Valve's signing identity. Use the bundle check as the test verifier.
verify_steam() { verify_app "$1"; }
steam_target="${target%/*}/Steam.app"
mode=partial-copy
rc=0
replace_tree "$source" "$steam_target" verify_steam || rc=$?
[ "$rc" = 137 ]
[ ! -e "$steam_target" ]
mode=success
replace_tree "$source" "$steam_target" verify_steam
same_tree "$source" "$steam_target"
[ -z "$(find "${steam_target%/*}" -maxdepth 1 -name '.Steam.app.install.??????')" ]
if replace_tree "$old" "$steam_target" verify_steam; then exit 1; fi
same_tree "$source" "$steam_target"
echo "PASS Steam copy SIGKILL leaves no partial app, and retry publishes only when absent"

command ditto "$source" "$backup"
chmod u-w "$backup/Contents/MacOS"
replace_tree "$source" "$target" verify_app
[ ! -w "$backup/Contents/MacOS" ]
/usr/bin/codesign --verify --strict --deep "$backup"
chmod u+w "$backup/Contents/MacOS"
clean
rm -rf "$target"
command ditto "$old" "$target"
printf damaged > "$target/Contents/Resources/old only"
replace_tree "$source" "$target" verify_app
same_tree "$source" "$backup"
clean
rm -rf "$target" "$backup"
command ditto "$old" "$target"
echo "PASS shell preserves protected backups and never promotes a damaged bundle"

command ditto "$source" "$backup"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.Unrelated' "$backup/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$backup" 2>/dev/null
if replace_tree "$source" "$target" verify_app; then exit 1; fi
same_tree "$old" "$target"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$backup/Contents/Info.plist")" = com.example.Unrelated ]
/usr/bin/codesign --verify --strict --deep "$backup"
rm -rf "$backup"
echo "PASS shell refuses to recycle an unrelated backup bundle"

mkdir "$work/empty"
for verify in verify_app verify_toolkit; do
    if replace_tree "$work/empty" "$target" "$verify"; then exit 1; fi
    same_tree "$old" "$target"
    clean
    echo "PASS reject empty payload for $verify"
done

chmod u-w "${target%/*}"
if replace_tree "$source" "$target" verify_app; then exit 1; fi
same_tree "$old" "$target"
chmod u+w "${target%/*}"
echo "PASS read-only destination parent"

rm -rf "$target"
ln -s "$old" "$target"
if replace_tree "$source" "$target" verify_app; then exit 1; fi
[ -L "$target" ]
rm "$target"
touch "$target"
if replace_tree "$source" "$target" verify_app; then exit 1; fi
[ -f "$target" ]
rm "$target"
echo "PASS reject symlink and regular-file destinations"

toolkit="$work/toolkit"
mkdir -p "$toolkit/external/D3DMetal.framework" "$toolkit/wine/x86_64-windows"
printf framework > "$toolkit/external/D3DMetal.framework/D3DMetal"
printf shared > "$toolkit/external/libd3dshared.dylib"
if verify_toolkit "$toolkit"; then exit 1; fi
for dll in "$toolkit/wine/x86_64-windows/"{d3d10,d3d11,d3d12,dxgi}.dll; do
    printf '%064dWine builtin DLL\0' 0 > "$dll"
done
replace_tree "$toolkit" "$work/Fake Applications/gptk" verify_toolkit
verify_toolkit "$work/Fake Applications/gptk"
echo "PASS fresh toolkit publication and required forwarders"

entry="$work/entry"
mkdir -p "$entry/Applications/.Bridgeplay.app.install.legacy/previous" "$entry/home" "$entry/tmp" "$entry/bin"
command ditto "$old" "$entry/Applications/.Bridgeplay.app.install.legacy/previous/Bridgeplay.app"
sed -e "s|/Applications|$entry/Applications|g" \
    -e "s|^app_requirement=.*|app_requirement='=identifier \"com.bridgeplay.Bridgeplay\"'|" \
    "${1:-installer/Install.command}" > "$entry/Install.command"
cp "$real_helper" "$entry/replace-tree"
cat > "$entry/bin/curl" <<'STUB'
#!/bin/bash
[ -d "$ENTRY_APPS/Bridgeplay.app/Contents" ] || exit 98
printf reached > "$ENTRY_APPS/download-reached"
exit 22
STUB
chmod +x "$entry/bin/curl"
failed_app_download() {
    if env HOME="$entry/home" TMPDIR="$entry/tmp" PATH="$entry/bin:$PATH" ENTRY_APPS="$entry/Applications" \
        BRIDGEPLAY_INSTALL_APP=1 BRIDGEPLAY_NONINTERACTIVE=1 /bin/bash "$entry/Install.command"; then
        return 1
    fi
    [ -f "$entry/Applications/download-reached" ]
}
failed_app_download
same_tree "$old" "$entry/Applications/Bridgeplay.app"
[ ! -e "$entry/Applications/.Bridgeplay.app.install.legacy/previous/Bridgeplay.app" ]
scratch="$entry/tmp/bridgeplay-installer-$(id -u)"
[ ! -e "$scratch/work" ]
echo "PASS shell entry restores legacy app before a failed download"

mv "$entry/Applications/Bridgeplay.app" "$entry/Applications/.Bridgeplay.app.previous"
rm "$entry/Applications/download-reached"
failed_app_download
same_tree "$old" "$entry/Applications/Bridgeplay.app"
echo "PASS shell entry restores the canonical backup before a failed download"

mv "$entry/Applications/Bridgeplay.app" "$entry/Applications/.Bridgeplay.app.previous-$(uuidgen)"
printf damaged > "$entry/Applications/.Bridgeplay.app.previous"
rm "$entry/Applications/download-reached"
failed_app_download
[ "$(cat "$entry/Applications/.Bridgeplay.app.previous")" = damaged ]
same_tree "$old" "$entry/Applications/Bridgeplay.app"
echo "PASS shell recovers from a legacy copy alongside an invalid canonical backup"
replace_tree "$source" "$entry/Applications/Bridgeplay.app" verify_app
same_tree "$source" "$entry/Applications/Bridgeplay.app"
same_tree "$old" "$entry/Applications/.Bridgeplay.app.previous"
preserved=$(find "$entry/Applications" -name '.BridgeplayUnverified-*' -type f)
[ "$(cat "$preserved")" = damaged ]
echo "PASS shell update after legacy recovery preserves the invalid canonical entry"
rm -rf "$entry/Applications/Bridgeplay.app"
command ditto "$old" "$entry/Applications/Bridgeplay.app"


rm -rf "$entry/Applications/.Bridgeplay.app.previous" "$entry/Applications/download-reached"
command ditto "$source" "$entry/Applications/.Bridgeplay.app.previous"
stale="$entry/Applications/.BridgeplayStage-$(uuidgen)"
mkdir "$stale"
printf partial > "$stale/payload"
failed_app_download
[ ! -e "$stale" ]
same_tree "$old" "$entry/Applications/Bridgeplay.app"
same_tree "$source" "$entry/Applications/.Bridgeplay.app.previous"
echo "PASS shell removes inactive staging even when the next download fails"


cat > "$entry/bin/curl" <<'STUB'
#!/bin/bash
while [ "$#" -gt 0 ] && [ "$1" != -o ]; do shift; done
[ "$#" -ge 2 ] || exit 97
output="$2"
case "$output" in "$TMPDIR/"*) ;; *) exit 97 ;; esac
if [ "$DOWNLOAD_MODE" = kill ]; then
    printf partial > "$output"
    printf '%s\n' "$output" > "$ENTRY_APPS/download-path"
    kill -KILL "$PPID"
elif [ "$DOWNLOAD_MODE" = block ]; then
    printf live > "$output"
    printf '%s\n' "$output" > "$ENTRY_GATE"
    for ((i=0; i<100; i++)); do
        [ ! -e "$ENTRY_RELEASE" ] || break
        sleep 0.1
    done
else
    stale=$(cat "$ENTRY_APPS/download-path")
    [ ! -e "$stale" ] || exit 97
    printf retried > "$ENTRY_APPS/download-reached"
fi
exit 22
STUB
run_entry() {
    exec env HOME="$entry/home" TMPDIR="$entry/tmp" PATH="$entry/bin:$PATH" ENTRY_APPS="$entry/Applications" \
        ENTRY_GATE="$entry/gate" ENTRY_RELEASE="$entry/release" DOWNLOAD_MODE="$1" \
        BRIDGEPLAY_INSTALL_APP="$2" BRIDGEPLAY_NONINTERACTIVE=1 /bin/bash "$entry/Install.command"
}
for download in app steam; do
    install=1
    if [ "$download" = steam ]; then install=0; fi
    rc=0
    (run_entry kill "$install") || rc=$?
    [ "$rc" = 137 ]
    output=$(cat "$entry/Applications/download-path")
    [ "$(cat "$output")" = partial ]
    # The orphaned curl stub can briefly retain the inherited lock after the shell dies.
    if [ -f "$scratch/install.lock" ]; then
        for ((i=0; i<100; i++)); do
            "$real_helper" lock "$scratch/install.lock" /usr/bin/true && break
            sleep 0.1
        done
    fi
    rm -f "$entry/Applications/download-reached"
    if (run_entry retry "$install"); then exit 1; fi
    [ -f "$entry/Applications/download-reached" ] || { echo "FAIL stale $download scratch was not reclaimed" >&2; exit 1; }
    [ ! -e "$output" ]
    [ ! -e "$scratch/work" ]
    echo "PASS SIGKILL during shell $download download and stale scratch cleanup"
done
(run_entry block 1) &
active=$!
for ((i=0; i<100; i++)); do
    [ ! -e "$entry/gate" ] || break
    sleep 0.1
done
output=$(cat "$entry/gate")
rm -f "$entry/Applications/download-reached"
rc=0
(run_entry retry 1) || rc=$?
result=$(cat "$output")
touch "$entry/release"
wait "$active" || true
[ "$rc" = 1 ]
[ ! -e "$entry/Applications/download-reached" ]
[ "$result" = live ]
[ ! -e "$scratch/work" ]
echo "PASS a concurrent installer preserves the active download scratch"
