#!/bin/sh
# np-test-game.sh refuses a game with a native Mac version, and refuses when it can't tell.
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
[ -n "$work" ] && [ -d "$work" ] || exit 1
trap 'rm -rf "$work"' EXIT

sup="$work/Library/Application Support"
mkdir -p "$sup/Steam/steamapps" "$sup/Steam/appcache" "$sup/bridgeplay" "$work/bin" "$work/repo/scripts"
cp "$root/scripts/np-test-game.sh" "$work/repo/scripts/"
# If a refusal ever breaks, the script must not reach the real Steam.
printf '#!/bin/sh\necho "open called: $*"; exit 1\n' > "$work/bin/open"
chmod +x "$work/bin/open"
printf '"AppState"\n{\n\t"name"\t\t"Game 100"\n\t"installdir"\t\t"G100"\n}\n' \
  > "$sup/Steam/steamapps/appmanifest_100.acf"

run() { HOME="$work" PATH="$work/bin:$PATH" bash "$work/repo/scripts/np-test-game.sh" --seconds 0 "$@" 2>&1; }

fail=0
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"can't confirm Game 100 (100) is Windows-only"*) ;; *) echo "FAIL no helper: $rc $out"; fail=1 ;; esac

printf '#!/bin/sh\necho mac=7,100,9\necho windows=100,200\n' > "$sup/bridgeplay/appinfo"
chmod +x "$sup/bridgeplay/appinfo"
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"Game 100 (100) has a native Mac version"*) ;; *) echo "FAIL native: $rc $out"; fail=1 ;; esac

printf '#!/bin/sh\necho mac=\necho windows=200\n' > "$sup/bridgeplay/appinfo"
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"can't confirm Game 100 (100) is Windows-only"*) ;; *) echo "FAIL unknown: $rc $out"; fail=1 ;; esac

fixdir="$sup/bridgeplay/gamefixes"
mkdir -p "$fixdir" "$sup/Steam/steamapps/common/G100"
touch "$sup/Steam/steamapps/common/G100/game.exe"
printf 'BACKEND=dxvk\nEXTRA=keep\n' > "$work/original"
cp "$work/original" "$fixdir/100.conf"
printf '#!/bin/sh\necho windows=100\n' > "$sup/bridgeplay/appinfo"
cat > "$work/bin/cp" <<'EOF'
#!/bin/sh
if [ "${FAIL_BACKUP:-0}" = 1 ] && [ "$1" = -p ]; then
  printf partial > "$3"
  exit 1
fi
exec /bin/cp "$@"
EOF
cat > "$work/bin/mv" <<'EOF'
#!/bin/sh
case "$2" in */orig.conf) [ "${FAIL_RESTORE:-0}" != 1 ] || exit 1 ;; esac
exec /bin/mv "$@"
EOF
cat > "$work/bin/open" <<'EOF'
#!/bin/sh
touch "$HOME/opened"
EOF
cat > "$work/bin/ps" <<'EOF'
#!/bin/sh
[ ! -f "$HOME/opened" ] || printf '%s wine C:\\game.exe\n' "$TEST_PID"
EOF
cat > "$work/bin/date" <<'EOF'
#!/bin/sh
if [ "$1" = +%s ]; then
  t=$(cat "$HOME/clock" 2>/dev/null || echo 0)
  echo $((t + 30)) | tee "$HOME/clock"
else
  exec /bin/date "$@"
fi
EOF
printf '#!/bin/sh\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*

# Only a fixture process can become a candidate for the old basename-based stop.
sleep 60 &
TEST_PID=$!
export TEST_PID
trap 'kill "$TEST_PID" 2>/dev/null || true; wait "$TEST_PID" 2>/dev/null || true; rm -rf "$work"' EXIT

out="$(FAIL_BACKUP=1 run 100 --backend dxmt)" && rc=0 || rc=$?
if [ "$rc" != 64 ] || [ -e "$work/opened" ] || ! cmp -s "$work/original" "$fixdir/100.conf"; then
  echo "FAIL partial backup: $rc $out"; fail=1
fi

out="$(run 100 --backend dxmt --stop)" && rc=0 || rc=$?
if [ "$rc" != 0 ] || ! kill -0 "$TEST_PID" 2>/dev/null || ! cmp -s "$work/original" "$fixdir/100.conf"; then
  echo "FAIL stop or restore: $rc $out"; fail=1
fi

rm -f "$work/opened"
out="$(FAIL_RESTORE=1 run 100 --backend dxmt)" && rc=0 || rc=$?
if [ "$rc" != 64 ] || ! cmp -s "$work/original" "$fixdir/.100.test/orig.conf"; then
  echo "FAIL recovery after failed restore: $rc $out"; fail=1
fi

[ "$fail" = 0 ] && echo "np-test-game: 6 passed (platform checks, backup, stop, restore)"
exit "$fail"
