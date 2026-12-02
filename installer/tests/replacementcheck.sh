#!/bin/bash
set -eu

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^replace_tree() (/,/^)/p' "${1:-installer/Install.command}" > "$work/block.sh"
# shellcheck disable=SC1091 # block.sh is cut out of Install.command above
. "$work/block.sh"
say() { :; }

source="$work/source"
target="$work/Applications/Bridgeplay.app"
mkdir -p "$source" "$target"
printf new > "$source/file"
chmod +x "$source/file"
printf old > "$target/file"

ditto() {
    mkdir -p "$2"
    case "$mode" in
        partial) return 1 ;;
        corrupt) printf 'bad' > "$2/file" ;;
        permissions) command ditto "$@" && chmod -x "$2/file" ;;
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
    if replace_tree "$source" "$target"; then
        echo "replacement unexpectedly succeeded: $mode" >&2
        exit 1
    fi
    [ "$(cat "$target/file")" = old ]
done

mode=success
replace_tree "$source" "$target"
[ "$(cat "$target/file")" = new ]
[ "$(cat "$work"/Applications/.Bridgeplay.app.install.*/previous/Bridgeplay.app/file)" = old ]
echo "replacementcheck: ok"
