#!/bin/sh
# np-test-game.sh refuses a game with a native Mac version, and refuses when it can't tell.
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
[ -n "$work" ] && [ -d "$work" ] || exit 1
trap 'rm -rf "$work"' EXIT

sup="$work/Library/Application Support"
mkdir -p "$sup/Steam/steamapps" "$sup/Steam/appcache" "$sup/bridgeplay"
printf '"AppState"\n{\n\t"name"\t\t"Game 100"\n\t"installdir"\t\t"G100"\n}\n' \
  > "$sup/Steam/steamapps/appmanifest_100.acf"

run() { HOME="$work" bash "$root/scripts/np-test-game.sh" "$1" --seconds 1 2>&1; }

fail=0
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"can't read Steam's platform list"*) ;; *) echo "FAIL no helper: $rc $out"; fail=1 ;; esac

printf '#!/bin/sh\necho mac=7,100,9\necho windows=100,200\n' > "$sup/bridgeplay/appinfo"
chmod +x "$sup/bridgeplay/appinfo"
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"Game 100 (100) has a native Mac version"*) ;; *) echo "FAIL native: $rc $out"; fail=1 ;; esac

[ "$fail" = 0 ] && echo "np-test-game: native Mac games and an unreadable platform list are refused"
exit "$fail"
