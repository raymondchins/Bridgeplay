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

# Exercise the engine's media invocation with a cache-only Meson and an archive-only library.
CACHE="$tmp/caller cache" MEDIA=$tmp/media-build MEDIA_SCRIPT=$tmp/media.sh
export JOBS=1 PINS
mkdir -p "$CACHE/cache" "$REPO/media" "$MEDIA"
echo meson > "$CACHE/cache/meson.tar"
echo glib > "$REPO/media/glib.tar"
PINS="meson|1|unused/meson.tar|$(sha256 "$CACHE/cache/meson.tar")
glib|1|unused/glib.tar|$(sha256 "$REPO/media/glib.tar")"
{
  echo "set -eu; DL=\$1/downloads; step() { :; }; curl() { exit 71; }"
  sed -n '/^CACHE=/p; /^sha256() /p; /^pin() /p; /^tarball() /p; /^fetch() {$/,/^}$/p' "$(dirname "$script")/build-arm64-media.sh"
  echo 'fetch meson; fetch glib'
} > "$MEDIA_SCRIPT"
eval "$(sed -n '/^  media_sources=/,/^    || die "scripts\/build-arm64-media.sh failed"/p' "$script")"
cmp "$CACHE/cache/meson.tar" "$MEDIA/downloads/meson/meson.tar"
cmp "$REPO/media/glib.tar" "$MEDIA/downloads/glib/glib.tar"
