#!/bin/bash
set -eu

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^replace_tree() (/,/^# Valve/{ /^# Valve/!p; }' "${1:-installer/Install.command}" > "$work/block.sh"
# shellcheck disable=SC1091 # block.sh is cut out of Install.command above
. "$work/block.sh"
say() { :; }

source="$work/source"
target="$work/Applications/Bridgeplay.app"
export app_tmp=""
executable=Contents/MacOS/BridgeplayApp
mkdir -p "$source/Contents/MacOS" "$target"
printf new > "$source/$executable"
chmod +x "$source/$executable"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.bridgeplay.Bridgeplay' \
    -c 'Add :CFBundleExecutable string BridgeplayApp' "$source/Contents/Info.plist" >/dev/null
printf old > "$target/file"

ditto() {
    mkdir -p "$2"
    case "$mode" in
        partial) return 1 ;;
        corrupt) command ditto "$@" && printf 'bad' > "$2/$executable" ;;
        permissions) command ditto "$@" && chmod -x "$2/$executable" ;;
        *) command ditto "$@" ;;
    esac
}

mv() {
    if [ "$mode" = publish-fails ] && [[ "$2" == */.Bridgeplay.app.install.*/Bridgeplay.app && "$2" != */previous/Bridgeplay.app ]]; then
        return 1
    fi
    command mv "$@"
}

for mode in partial corrupt permissions publish-fails; do
    if replace_tree "$source" "$target" verify_app; then
        echo "replacement unexpectedly succeeded: $mode" >&2
        exit 1
    fi
    [ "$(cat "$target/file")" = old ]
done

mode=success
mkdir "$work/empty"
for verify in verify_app verify_toolkit; do
    if replace_tree "$work/empty" "$target" "$verify"; then
        echo "empty replacement unexpectedly accepted: $verify" >&2
        exit 1
    fi
    [ "$(cat "$target/file")" = old ]
done
replace_tree "$source" "$target" verify_app
[ "$(cat "$target/$executable")" = new ]
[ "$(cat "$work"/Applications/.Bridgeplay.app.install.*/previous/Bridgeplay.app/file)" = old ]

toolkit="$work/toolkit"
mkdir -p "$toolkit/external/D3DMetal.framework" "$toolkit/wine/x86_64-windows"
printf framework > "$toolkit/external/D3DMetal.framework/D3DMetal"
printf shared > "$toolkit/external/libd3dshared.dylib"
if verify_toolkit "$toolkit"; then
    echo "toolkit without Wine forwarders unexpectedly accepted" >&2
    exit 1
fi
for dll in "$toolkit/wine/x86_64-windows/"{d3d10,d3d11,d3d12,dxgi}.dll; do
    printf '%064dWine builtin DLL\0' 0 > "$dll"
done
replace_tree "$toolkit" "$work/Applications/gptk" verify_toolkit
verify_toolkit "$work/Applications/gptk"
echo "replacementcheck: ok"
