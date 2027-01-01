#!/bin/sh
# np-test-game.sh refuses a game with a native Mac version, and refuses when it can't tell.
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/bridgeplay-test-game.XXXXXX")"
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

run() {
  if [ "${INTERRUPT_LOCK:-0}" = 1 ]; then
    HOME="$work" PATH="$work/bin:$PATH" python3 -c \
      'import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:], start_new_session=True).returncode)' \
      bash "$work/repo/scripts/np-test-game.sh" --seconds 0 "$@" 2>&1
  else
    HOME="$work" PATH="$work/bin:$PATH" bash "$work/repo/scripts/np-test-game.sh" --seconds 0 "$@" 2>&1
  fi
}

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

printf '#!/bin/sh\necho mac=100\necho windows=100\necho mac64=100\necho mac32=100\n' > "$sup/bridgeplay/appinfo"
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"has a native Mac version"*) ;; *) echo "FAIL conflicting bits: $rc $out"; fail=1 ;; esac

printf '#!/bin/sh\necho mac=100\necho windows=200\necho mac32=100\n' > "$sup/bridgeplay/appinfo"
out="$(run 100)" && rc=0 || rc=$?
case "$rc:$out" in 64:*"can't confirm Game 100"*) ;; *) echo "FAIL Mac only: $rc $out"; fail=1 ;; esac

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
cat > "$work/bin/python3" <<'EOF'
#!/bin/sh
phase=publish
[ ! -e "$HOME/opened" ] || phase=restore
[ "${FAIL_RESTORE:-0}:$phase" != 1:restore ] || exit 1
if [ "${RACE_FIX:-0}" = "$phase" ] || [ -n "${FIX_FS:-}" ]; then
  exec /usr/bin/python3 -c '
import ctypes, errno, filecmp, os, stat, sys
from pathlib import Path
sys.argv = sys.argv[1:]
filesystem = os.environ.get("FIX_FS")
if filesystem:
    library = ctypes.CDLL(None, use_errno=True)
    rename = library.renamex_np
    def rename_for_volume(source, dest, flags, native=rename):
        if flags == 0x2 or filesystem == "exfat":
            ctypes.set_errno(errno.ENOTSUP)
            return -1
        return native(source, dest, flags)
    library.renamex_np = rename_for_volume
    ctypes.CDLL = lambda *args, **kwargs: library
    if filesystem == "exfat":
        def no_hardlinks(*args):
            raise OSError(errno.ENOTSUP, "hard links unavailable")
        os.link = no_hardlinks
        native_fstat = os.fstat
        def fstat_before_allocation(fd):
            info = native_fstat(fd)
            if stat.S_ISREG(info.st_mode) and info.st_size == 0 and os.path.exists(sys.argv[1]):
                if info.st_ino == os.lstat(sys.argv[1]).st_ino:
                    fields = list(info)
                    fields[stat.ST_INO] = 0
                    return os.stat_result(fields)
            return info
        os.fstat = fstat_before_allocation

if os.environ.get("RACE_FIX") == sys.argv[2]:
    compare = filecmp.cmp
    def race(path, *args, **kwargs):
        result = compare(path, *args, **kwargs)
        if path == sys.argv[1]:
            filecmp.cmp = compare
            edit = Path(path + ".saved")
            edit.write_bytes(Path(path).read_bytes() + b"USER=racing save\n")
            os.replace(edit, path)
        return result
    filecmp.cmp = race

exec(sys.stdin.read())
' "$@"
fi
exec /usr/bin/python3 "$@"
EOF
cat > "$work/bin/open" <<'EOF'
#!/bin/sh
fix="$HOME/Library/Application Support/bridgeplay/gamefixes/100.conf"
cp "$fix" "$HOME/opened"
if [ "${EDIT_FIX:-0}" = 1 ]; then
  printf 'USER=edit\n' >> "$fix"
fi
if [ "${LATE_EDIT:-0}" = 1 ]; then
  (
    exec 3>>"$fix"
    touch "$HOME/editor-open"
    i=0
    while [ ! -e "$HOME/write-edit" ] && [ "$i" -lt 600 ]; do
      /bin/sleep .05
      i=$((i + 1))
    done
    printf 'USER=late save\n' >&3
    exec 3>&-
    touch "$HOME/editor-done"
  ) </dev/null >/dev/null 2>&1 &
  until [ -e "$HOME/editor-open" ]; do /bin/sleep .05; done
fi
EOF
cat > "$work/bin/mkdir" <<'EOF'
#!/bin/sh
/bin/mkdir "$@" || exit $?
case "${3:-}" in */.100.test) [ "${INTERRUPT_LOCK:-0}" != 1 ] || kill -TERM 0 ;; esac
EOF
cat > "$work/bin/ps" <<'EOF'
#!/bin/sh
[ "${NO_LAUNCH:-0}" = 1 ] || [ ! -f "$HOME/opened" ] || printf '%s wine C:\\game.exe\n' "$TEST_PID"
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
rm -f "$work/opened"
cp "$work/original" "$fixdir/100.conf"
out="$(INTERRUPT_LOCK=1 run 100 --backend dxmt)" && rc=0 || rc=$?
if [ "$rc" != 130 ] || [ -e "$work/opened" ] || [ -e "$fixdir/.100.test" ]; then
  echo "FAIL signal during lock acquisition: $rc $out"; fail=1
fi

rm -f "$work/opened"
cp "$work/original" "$fixdir/100.conf"
# The stub launch below must also accept a confirmed i386-only Mac port.
printf '#!/bin/sh\necho mac=100\necho windows=100\necho mac32=100\n' > "$sup/bridgeplay/appinfo"
out="$(run 100 --backend dxmt --stop)" && rc=0 || rc=$?
if [ "$rc" != 65 ] || ! kill -0 "$TEST_PID" 2>/dev/null ||
  ! printf '%s\n' "$out" | grep -q '"verdict": "running"' ||
  ! grep -qx 'BACKEND=dxmt' "$work/opened" || ! grep -qx 'EXTRA=keep' "$work/opened" ||
  ! cmp -s "$work/original" "$fixdir/100.conf"; then
  echo "FAIL stop or restore: $rc $out"; fail=1
fi

rm -f "$work/opened"
out="$(NO_LAUNCH=1 run 100 --backend dxmt --stop)" && rc=0 || rc=$?
if [ "$rc" != 2 ] || ! printf '%s\n' "$out" | grep -q '"verdict": "no_launch"'; then
  echo "FAIL stop must preserve no-launch verdict: $rc $out"; fail=1
fi

compat="$sup/Steam/steamapps/compatdata/100"
mkdir -p "$compat/pfx"
cat > "$work/bin/wineserver" <<'EOF'
#!/bin/sh
printf '%s\n' "$WINEPREFIX" "$*" > "$HOME/stopped"
EOF
chmod +x "$work/bin/wineserver"
printf 'WINESERVER=%s\n' "$work/bin/wineserver" > "$compat/bridgeplay-run.log"
rm -f "$work/opened"
out="$(run 100 --backend dxmt --stop)" && rc=0 || rc=$?
printf '%s\n' "$compat/pfx" -k > "$work/want-stop"
if [ "$rc" != 0 ] || ! cmp -s "$work/want-stop" "$work/stopped"; then
  echo "FAIL prefix stop: $rc $out"; fail=1
fi

rm -f "$work/opened"
out="$(EDIT_FIX=1 run 100 --backend dxmt)" && rc=0 || rc=$?
if [ "$rc" != 64 ] || ! grep -qx 'USER=edit' "$fixdir/100.conf" ||
  ! cmp -s "$work/original" "$fixdir/.100.test/orig.conf"; then
  echo "FAIL concurrent gamefix edit: $rc $out"; fail=1
fi
rm -rf "$fixdir/.100.test"
cp "$work/original" "$fixdir/100.conf"

for phase in publish restore; do
  rm -f "$work/opened"
  out="$(RACE_FIX="$phase" run 100 --backend dxmt)" && rc=0 || rc=$?
  if [ "$rc" != 64 ] || ! grep -qx 'USER=racing save' "$fixdir/100.conf" ||
    ! cmp -s "$work/original" "$fixdir/.100.test/orig.conf"; then
    echo "FAIL save racing $phase: $rc $out"; fail=1
  fi
  rm -rf "$fixdir/.100.test"
  cp "$work/original" "$fixdir/100.conf"
done

rm -f "$work/opened" "$fixdir/100.conf"
out="$(run 100 --backend dxmt)" && rc=0 || rc=$?
if [ "$rc" != 0 ] || [ -e "$fixdir/100.conf" ] || ! grep -qx 'BACKEND=dxmt' "$work/opened"; then
  echo "FAIL temporary gamefix: $rc $out"; fail=1
fi
cp "$work/original" "$fixdir/100.conf"

for existing in yes no; do
  rm -f "$work/opened" "$work/editor-open" "$work/editor-done" "$work/write-edit"
  [ "$existing" = yes ] || rm -f "$fixdir/100.conf"
  out="$(LATE_EDIT=1 run 100 --backend dxmt)" && rc=0 || rc=$?
  touch "$work/write-edit"
  i=0
  while [ ! -e "$work/editor-done" ] && [ "$i" -lt 100 ]; do
    sleep .05
    i=$((i + 1))
  done
  if [ "$rc" != 64 ] || ! grep -qx 'USER=late save' "$fixdir/.100.test/displaced"; then
    echo "FAIL late save (existing gamefix: $existing): $rc $out"; fail=1
  fi
  if [ "$existing" = yes ] && ! cmp -s "$work/original" "$fixdir/100.conf"; then
    echo "FAIL late save: original gamefix was not restored"; fail=1
  elif [ "$existing" = no ] && [ -e "$fixdir/100.conf" ]; then
    echo "FAIL late save: temporary gamefix is still active"; fail=1
  fi
  rm -rf "$fixdir/.100.test"
done

for filesystem in hfs exfat; do
  cp "$work/original" "$fixdir/100.conf"
  rm -f "$work/opened"
  out="$(FIX_FS="$filesystem" run 100 --backend dxmt)" && rc=0 || rc=$?
  if [ "$rc" != 0 ] || ! cmp -s "$work/original" "$fixdir/100.conf" ||
    ! grep -qx 'BACKEND=dxmt' "$work/opened" || [ -e "$fixdir/.100.test" ]; then
    echo "FAIL $filesystem override with an original: $rc $out"; fail=1
  fi
  rm -rf "$fixdir/.100.test"
  rm -f "$work/opened" "$fixdir/100.conf"
  out="$(FIX_FS="$filesystem" run 100 --backend dxmt)" && rc=0 || rc=$?
  if [ "$rc" != 0 ] || [ -e "$fixdir/100.conf" ] ||
    ! grep -qx 'BACKEND=dxmt' "$work/opened" || [ -e "$fixdir/.100.test" ]; then
    echo "FAIL $filesystem override without an original: $rc $out"; fail=1
  fi
  rm -rf "$fixdir/.100.test"
done

cp "$work/original" "$fixdir/100.conf"
rm -f "$work/opened"
exec 3>>"$fixdir/100.conf"
out="$(FIX_FS=exfat run 100 --backend dxmt 3>&-)" && rc=0 || rc=$?
printf 'USER=late save to the original\n' >&3
exec 3>&-
if [ "$rc" != 64 ] || ! cmp -s "$work/original" "$fixdir/100.conf" ||
  ! grep -qx 'USER=late save to the original' "$fixdir/.100.test/original"; then
  echo "FAIL late save to a copied original: $rc $out"; fail=1
fi
rm -rf "$fixdir/.100.test"

cp "$work/original" "$fixdir/100.conf"
rm -f "$work/opened" "$work/stopped"
out="$(FAIL_RESTORE=1 run 100 --backend dxmt --stop)" && rc=0 || rc=$?
if [ "$rc" != 64 ] || ! cmp -s "$work/original" "$fixdir/.100.test/orig.conf" ||
  ! cmp -s "$work/want-stop" "$work/stopped" || ! printf '%s\n' "$out" | grep -q '"verdict": "running"'; then
  echo "FAIL recovery after failed restore: $rc $out"; fail=1
fi

[ "$fail" = 0 ] && echo "np-test-game: 22 passed (platform checks, backup, stop, restore)"
exit "$fail"
