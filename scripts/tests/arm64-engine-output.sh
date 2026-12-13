#!/bin/bash
set -euo pipefail

script=$(dirname "$0")/../build-arm64-engine.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
locks=$(sed -n '/^lock_take() {$/,/^}$/p; /^lock_drop() {$/,/^}$/p; /^step() /p; /^die() /p' "$script")
(
  eval "$locks"
  LOCK=$tmp/lock
  lock_take
  test -d "$LOCK"
  lock_drop
  test ! -e "$LOCK"
)
# A missing parent and a regular file both need an immediate error, never a wait.
touch "$tmp/file"
python3 -I - "$locks" "$tmp/missing/lock" "$tmp/file" <<'PY'
import subprocess, sys
for path in sys.argv[2:]:
    result = subprocess.run(["bash", "-c", sys.argv[1] + '\nLOCK=$1; lock_take', "test", path],
                            capture_output=True, text=True, timeout=4)
    assert result.returncode and path in result.stderr, result
PY

archive=$tmp/engine source_archive=$tmp/source manifest=$tmp/manifest
publish=$(sed -n '/^python3 -I - .*archive.*manifest/,/^PY$/p' "$script")
for path in "$archive" "$source_archive" "$manifest"; do echo old > "$path"; done
echo engine > "$archive.part"
echo invalid > "$manifest.part"
if eval "$publish" 2>"$tmp/error"; then exit 1; fi
grep -q JSONDecodeError "$tmp/error"

# A missing second archive forces rollback after the first rename.
echo '{}' > "$manifest.part"
if eval "$publish" 2>"$tmp/error"; then exit 1; fi
grep -q FileNotFoundError "$tmp/error"
for path in "$archive" "$source_archive" "$manifest"; do grep -qx old "$path"; done
echo engine > "$archive.part"
echo source > "$source_archive.part"
eval "$publish"
grep -qx engine "$archive"
grep -qx source "$source_archive"
grep -qx '{}' "$manifest"

eval "$(sed -n '/^checkout() {$/,/^}$/p; /^die() /p; /^sha256() /p' "$script")"
export SRC=$tmp PACKAGED=0
mkdir -p "$SRC/wine/.git"
git() {
  shift 2
  case $1 in
    cat-file) [ -f "$tmp/pin" ] ;;
    fetch) [ "$*" = 'fetch -q --depth 1 repo pin' ] && [ ! -f "$tmp/pin" ] && touch "$tmp/pin" ;;
    rev-parse) echo pin ;;
    checkout|clean|submodule|status) : ;;
    *) exit 70 ;;
  esac
}
checkout wine repo pin
test -f "$tmp/pin"
checkout wine repo pin

export REPO=$tmp
p=$REPO/'0001-a"b\c.patch'
touch "$p"
export sep=""
eval "$(sed -n '/^    key=.*python3/,/^    printf .*key"/p' "$script")" > "$tmp/key"
python3 -I -c 'import json,sys; assert list(json.loads("{"+open(sys.argv[1]).read()+"}")) == [sys.argv[2]]' "$tmp/key" "${p##*/}"
