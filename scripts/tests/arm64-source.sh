#!/bin/bash
set -euo pipefail

script=$(dirname "$0")/../build-arm64-engine.sh
eval "$(sed -n '/^checkout() {$/,/^}$/p; /^archive_tree() {$/,/^}$/p; /^fetch() {$/,/^}$/p; /^cached() {$/,/^}$/p; /^sha256() /p; /^die() /p' "$script")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
REPO="$tmp/source tree" SRC=$tmp/src SB=$tmp/output DL=$tmp/downloads
export CACHE="" PACKAGED=1
mkdir -p "$SRC" "$SB" "$DL" "$REPO"/{wine,fex,dxmt,libraries,addons,homebrew}
git() { exit 70; }
step() { :; }
curl() { exit 71; }
for tree in wine fex dxmt; do
  name=$tree
  if [ "$tree" = fex ]; then name=FEX; fi
  echo local > "$REPO/$tree/file"
  checkout "$name" unused unused
  grep -qx local "$SRC/$name/file"
  echo patched > "$SRC/$name/file"
  archive_tree "$SRC/$name" unused "$tree"
  grep -qx local "$SB/$tree/file"
done
for dir in libraries addons homebrew; do
  echo source > "$REPO/$dir/$dir.tar"
  fetch "$dir.tar" unused "$(sha256 "$REPO/$dir/$dir.tar")"
  cmp "$REPO/$dir/$dir.tar" "$DL/$dir.tar"
done
if (fetch libraries.tar unused wrong) 2>/dev/null; then exit 1; fi
