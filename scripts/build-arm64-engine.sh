#!/bin/bash
# Builds the free arm64 engine, "Bridgeplay ARM64.app": native arm64 Wine (athei/wine) with
# Bridgeplay's Wine patches (*-patch/arm64/), FEX ARM64EC and WOW64,
# DXMT 0.81, GnuTLS (schannel), SDL2 (winebus), wine-mono and Gecko, and the media stack from
# scripts/build-arm64-media.sh when that exists, in a CrossOver-style layout. Signs it with
# scripts/sign-arm64-loader.sh and writes the archive and engine-manifest.json.
# See docs/ARM64-ENGINE.md.
#
#   scripts/build-arm64-engine.sh [--unsigned] [--notarize] [--clean]
#
# --unsigned   skip the Developer ID signing (the loader stays ad hoc and cannot get hardware
#              TSO or 4 KiB pages; for build checks only)
# --notarize   pass --notarize to the signing script
# --clean      remove the build trees first
#
# Env: ARM64_ENGINE_WORK   build trees (default ~/bridgeplay-arm64-engine)
#      ARM64_ENGINE_OUT    archive and manifest (default $ARM64_ENGINE_WORK/out)
#      ARM64_ENGINE_CACHE  a directory holding earlier checkouts and downloads to copy instead
#                          of fetching: wine/ or src/ (athei/wine), FEX/, dxmt-v0.81.tar.gz and
#                          llvm-mingw-*.tar.xz, directly or under cache/. Each is checked
#                          against its pin and copied (APFS clone), never changed in place.
#      JOBS                parallel jobs (default: all cores)
#      ARM64_ENGINE_LOCK   a lock directory (mkdir) to hold while compiling and compressing, so
#                          timing runs on the same Mac are not skewed; waited for when taken
#      ARM64_ENGINE_MEDIA  1: scripts/build-arm64-media.sh must run; 0: skip it; unset: run it
#                          if it exists
# The signing script's own variables (identity, profile, notary profile) pass through.

set -euo pipefail

# ── Pins ────────────────────────────────────────────────────────────────
ENGINE_VERSION=12.0
ENGINE_BUILD=arm64fex-$ENGINE_VERSION
BUNDLE_NAME="Bridgeplay ARM64.app"
ARCHIVE_NAME=bridgeplay-arm64-engine-$ENGINE_VERSION.tar.xz
WINE_REPO=https://github.com/athei/wine
WINE_COMMIT=af7a71d3524c7187ea1896216c6a1602ef9c52bd
FEX_REPO=https://github.com/athei/FEX
FEX_COMMIT=7cfbcc683c86a9f239e076437afb44e89a1e3903
# The recipes the Wine and FEX steps follow (configure flags, CMake options, licence list).
MACH9_REPO=https://github.com/athei/mach9
MACH9_COMMIT=fc3481a1bebc3f68809d9accfad5c4f3da9bc5af
DXMT_VERSION=v0.81
DXMT_COMMIT=ca4f7fb1865e8b5bf4e09026ed1763898b2e6709
DXMT_TARBALL=dxmt-$DXMT_VERSION.tar.gz
DXMT_URL=https://github.com/3Shain/dxmt/releases/download/$DXMT_VERSION/$DXMT_TARBALL
DXMT_SHA256=476e59eccd974c3dc74510ea8a9d8d923684414ff1a67c3c76d919cc05eccbe3
DXMT_LICENSE_URL=https://raw.githubusercontent.com/3Shain/dxmt/$DXMT_COMMIT/LICENSE
DXMT_REPO=https://github.com/3Shain/dxmt
SOURCE_NAME=bridgeplay-arm64-engine-$ENGINE_VERSION-source
LLVM_MINGW_VERSION=20261117
LLVM_MINGW_TARBALL=llvm-mingw-$LLVM_MINGW_VERSION-ucrt-macos-universal.tar.xz
LLVM_MINGW_URL=https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$LLVM_MINGW_TARBALL
LLVM_MINGW_SHA256=98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa
# Wine loads FreeType by path (SONAME_LIBFREETYPE, patched below); it and the libraries it
# links come from these Homebrew kegs. CEILING: Homebrew bottles, pinned by version only —
# build FreeType from a pinned tarball for releases that must be bit-reproducible.
FREETYPE_KEG=freetype
# Libraries Wine loads by name, built here from release tarballs: GnuTLS on libtasn1, Nettle and GMP for
# schannel (HTTPS from Windows code), SDL2 with winemac-patch/sdl2-*.patch for winebus.
GMP_VERSION=6.3.0
GMP_URL=https://ftp.gnu.org/gnu/gmp/gmp-$GMP_VERSION.tar.xz
GMP_SHA256=a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898
LIBTASN1_VERSION=4.21.0
LIBTASN1_URL=https://ftp.gnu.org/gnu/libtasn1/libtasn1-$LIBTASN1_VERSION.tar.gz
LIBTASN1_SHA256=1d8a444a223cc5464240777346e125de51d8e6abf0b8bac742ac84609167dc87
NETTLE_VERSION=4.0
NETTLE_URL=https://ftp.gnu.org/gnu/nettle/nettle-$NETTLE_VERSION.tar.gz
NETTLE_SHA256=3addbc00da01846b232fb3bc453538ea5468da43033f21bb345cb1e9073f5094
GNUTLS_VERSION=3.8.14
GNUTLS_URL=https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/gnutls-$GNUTLS_VERSION.tar.xz
GNUTLS_SHA256=7e2d258071f5db9620aa7ff34259331d004f7beafa3eb18560cfaf60acfbf02a
SDL2_VERSION=2.32.10
SDL2_URL=https://github.com/libsdl-org/SDL/releases/download/release-$SDL2_VERSION/SDL2-$SDL2_VERSION.tar.gz
SDL2_SHA256=5f5993c530f084535c65a6879e9b26ad441169b3e25d789d83287040a9ca5165
SDL2_PATCHES="sdl2-iokit-gamepad-collection sdl2-iousb-xinput sdl2-iokit-unsigned-axes"
# Wine's add-ons at the versions dlls/appwiz.cpl/addons.c asks for, unpacked in share/wine so
# no prefix stops on the install dialog. wine-mono's arm64 package carries the arm64, x86 and
# x86-64 runtimes; Gecko has no arm64 build, x86 and x86-64 cover every game.
MONO_VERSION=11.3.0
MONO_URL=https://dl.winehq.org/wine/wine-mono/$MONO_VERSION
MONO_SHA256=227cbeef943c71d9bbcbd9d00ea026decbc4ecfb758346f13d2a34a7fd8ecfcf
MONO_SRC_SHA256=9f4f03285fbeed484980efbb1eba1c19069244aea401d2ff1585e3990782edf7
GECKO_VERSION=2.47.4
GECKO_URL=https://dl.winehq.org/wine/wine-gecko/$GECKO_VERSION
GECKO_X86_SHA256=2cfc8d5c948602e21eff8a78613e1826f2d033df9672cace87fed56e8310afb6
GECKO_X86_64_SHA256=fd88fc7e537d058d7a8abf0c1ebc90c574892a466de86706a26d254710a82814
GECKO_SRC_SHA256=bf31b6619570ce289f07298bdd670081635cd12104010050f06c16e44ccd153f
MACOS_FLOOR=27.0

# ── Arguments and paths ─────────────────────────────────────────────────
SIGN=1 NOTARIZE=0 CLEAN=0 PACKAGED=0
for arg in "$@"; do
  case $arg in
    --unsigned) SIGN=0 ;;
    --notarize) NOTARIZE=1 ;;
    --clean) CLEAN=1 ;;
    --from-source) PACKAGED=1 ;;
    *) echo "usage: $0 [--unsigned] [--notarize] [--clean] [--from-source]" >&2; exit 2 ;;
  esac
done
[ "$SIGN" = 1 ] || [ "$NOTARIZE" = 0 ] || { echo "--notarize needs signing" >&2; exit 2; }

REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=${ARM64_ENGINE_WORK:-$HOME/bridgeplay-arm64-engine}
if [ "$PACKAGED" = 1 ]; then
  [ -f "$REPO/wine-patches.txt" ] || { echo "Run --from-source from the extracted source archive" >&2; exit 1; }
  mkdir -p "$WORK"
  WORK=$(mktemp -d "$WORK/rebuild.XXXXXXXX")
  echo "Rebuilding in $WORK"
fi
OUT=${ARM64_ENGINE_OUT:-$WORK/out}
CACHE=${ARM64_ENGINE_CACHE:-}
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}
SRC=$WORK/src DL=$WORK/downloads BUILD=$WORK/build STAGE=$WORK/stage
BUNDLE=$STAGE/$BUNDLE_NAME
ROOT=$BUNDLE/Contents/SharedSupport/CrossOver

die() { echo "==> error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

[ "$(uname -m)" = arm64 ] || die "build on an Apple Silicon Mac"
BISON_BIN=$(brew --prefix bison 2>/dev/null)/bin
[ -x "$BISON_BIN/bison" ] || die "bison not found (brew install bison)"
export PATH="$BISON_BIN:$PATH"
[ -z "$CACHE" ] || [ ! -d "$CACHE/localbin" ] || export PATH="$PATH:$CACHE/localbin"
for tool in cmake ninja git xz flex pkg-config curl shasum; do
  command -v "$tool" >/dev/null || die "$tool not found"
done
FREETYPE_PREFIX=$(brew --prefix "$FREETYPE_KEG" 2>/dev/null) || true
[ -f "$FREETYPE_PREFIX/lib/libfreetype.6.dylib" ] || die "FreeType not found (brew install freetype)"

[ "$CLEAN" = 0 ] || rm -rf "$BUILD" "$STAGE"
mkdir -p "$SRC" "$DL" "$BUILD" "$STAGE" "$OUT"

sha256() { shasum -a 256 < "$1" | cut -d' ' -f1; }

LOCK=${ARM64_ENGINE_LOCK:-}
lock_take() {
  [ -n "$LOCK" ] || return 0
  step "waiting for $LOCK"
  python3 -I - "$LOCK" <<'PY' || return 1
import os, stat, sys, time

path = sys.argv[1]
while True:
    try:
        os.mkdir(path)
        break
    except FileExistsError:
        try:
            mode = os.lstat(path).st_mode
        except FileNotFoundError:
            continue  # The previous owner just released it.
        if not stat.S_ISDIR(mode):
            raise
        time.sleep(5)
PY
  trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
}
lock_drop() {
  [ -n "$LOCK" ] || return 0
  rmdir "$LOCK" 2>/dev/null || true
  trap - EXIT
}

# cached <name>: the first copy of a download in ARM64_ENGINE_CACHE, or nothing.
cached() {
  local p
  [ -n "$CACHE" ] || return 0
  for p in "$CACHE/$1" "$CACHE/cache/$1"; do
    if [ -f "$p" ]; then echo "$p"; return 0; fi
  done
}

# fetch <name> <url> <sha256>: the verified download in DL.
fetch() {
  local name=$1 url=$2 want=$3 dest=$DL/$1 from group
  if [ "$PACKAGED" = 1 ]; then
    for group in libraries addons homebrew; do
      from=$REPO/$group/$name
      [ -f "$from" ] || continue
      cp "$from" "$dest"
      [ "$(sha256 "$dest")" = "$want" ] || die "$group/$name does not match its pin"
      return 0
    done
  fi
  if [ -f "$dest" ] && [ "$(sha256 "$dest")" = "$want" ]; then return 0; fi
  from=$(cached "$name")
  if [ -n "$from" ] && [ "$(sha256 "$from")" = "$want" ]; then
    cp -c "$from" "$dest"
  else
    step "downloading $name"
    curl -fL --retry 3 -o "$dest.part" "$url"
    mv "$dest.part" "$dest"
  fi
  [ "$(sha256 "$dest")" = "$want" ] || die "$name does not match its pin $want"
}

# checkout <dir> <repo> <commit> <cache names...>: SRC/<dir> at the commit with a clean tree,
# copied from the cache when a clone there is at the commit, cloned otherwise.
checkout() {
  local dir=$SRC/$1 repo=$2 commit=$3 c submodule_status
  if [ "$PACKAGED" = 1 ]; then
    c=$1
    if [ "$c" = FEX ]; then c=fex; fi
    cp -R "$REPO/$c" "$dir"
    return
  fi
  shift 3
  if [ ! -e "$dir/.git" ]; then
    for c in "$@"; do
      if [ -n "$CACHE" ] && [ -e "$CACHE/$c/.git" ] \
        && [ "$(git -C "$CACHE/$c" rev-parse HEAD)" = "$commit" ]; then
        step "copying $CACHE/$c"
        cp -Rc "$CACHE/$c" "$dir"
        break
      fi
    done
  fi
  if [ ! -e "$dir/.git" ]; then
    step "cloning $repo"
    git init -q "$dir"
  fi
  if ! git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null; then
    GIT_TERMINAL_PROMPT=0 git -C "$dir" fetch -q --depth 1 "$repo" "$commit"
  fi
  # Tracked files back to the commit, so patches apply to a pristine tree on every run.
  git -C "$dir" checkout -q -f --detach "$commit"
  git -C "$dir" clean -q -fd  # files an earlier run's patches added
  git -C "$dir" submodule update -q --init --recursive
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] || die "$dir is not at $commit"
  [ -z "$(git -C "$dir" status --porcelain --untracked-files=no)" ] || die "$dir has local changes"
  submodule_status=$(git -C "$dir" submodule status --recursive)
  if grep -q '^[-+U]' <<<"$submodule_status"; then
    die "$dir submodules do not match $commit"
  fi
}

# ── Inputs ──────────────────────────────────────────────────────────────
fetch "$LLVM_MINGW_TARBALL" "$LLVM_MINGW_URL" "$LLVM_MINGW_SHA256"
fetch "$DXMT_TARBALL" "$DXMT_URL" "$DXMT_SHA256"
fetch "gmp-$GMP_VERSION.tar.xz" "$GMP_URL" "$GMP_SHA256"
fetch "libtasn1-$LIBTASN1_VERSION.tar.gz" "$LIBTASN1_URL" "$LIBTASN1_SHA256"
fetch "nettle-$NETTLE_VERSION.tar.gz" "$NETTLE_URL" "$NETTLE_SHA256"
fetch "gnutls-$GNUTLS_VERSION.tar.xz" "$GNUTLS_URL" "$GNUTLS_SHA256"
fetch "SDL2-$SDL2_VERSION.tar.gz" "$SDL2_URL" "$SDL2_SHA256"
MONO_TARBALL=wine-mono-$MONO_VERSION-arm64.tar.xz
fetch "$MONO_TARBALL" "$MONO_URL/$MONO_TARBALL" "$MONO_SHA256"
fetch "wine-mono-$MONO_VERSION-src.tar.xz" "$MONO_URL/wine-mono-$MONO_VERSION-src.tar.xz" "$MONO_SRC_SHA256"
fetch "wine-gecko-$GECKO_VERSION-x86.tar.xz" "$GECKO_URL/wine-gecko-$GECKO_VERSION-x86.tar.xz" "$GECKO_X86_SHA256"
fetch "wine-gecko-$GECKO_VERSION-x86_64.tar.xz" "$GECKO_URL/wine-gecko-$GECKO_VERSION-x86_64.tar.xz" "$GECKO_X86_64_SHA256"
fetch "wine-gecko-$GECKO_VERSION-src.tar.xz" "$GECKO_URL/wine-gecko-$GECKO_VERSION-src.tar.xz" "$GECKO_SRC_SHA256"
MINGW=$BUILD/llvm-mingw
if [ "$(cat "$MINGW/.sha256" 2>/dev/null)" != "$LLVM_MINGW_SHA256" ]; then
  step "unpacking llvm-mingw $LLVM_MINGW_VERSION"
  rm -rf "$MINGW" && mkdir -p "$MINGW"
  tar -xJf "$DL/$LLVM_MINGW_TARBALL" -C "$MINGW" --strip-components 1
  echo "$LLVM_MINGW_SHA256" > "$MINGW/.sha256"
fi
DXMT=$BUILD/dxmt
rm -rf "$DXMT" && mkdir -p "$DXMT"
tar -xzf "$DL/$DXMT_TARBALL" -C "$DXMT" --strip-components 1
# The release tarball carries no licence; this URL names the release commit.
if [ "$PACKAGED" = 1 ]; then
  cp "$REPO/dxmt/LICENSE" "$DL/dxmt-LICENSE"
else
  [ -s "$DL/dxmt-LICENSE" ] || curl -fsSL --retry 3 -o "$DL/dxmt-LICENSE" "$DXMT_LICENSE_URL"
fi

checkout wine "$WINE_REPO" "$WINE_COMMIT" wine src
# Not built here (the release binaries above are), only packed into the source archive.
checkout dxmt "$DXMT_REPO" "$DXMT_COMMIT" dxmt
checkout FEX "$FEX_REPO" "$FEX_COMMIT" FEX
# Wine patches: the steamclient redirect in Wine's own loader (ntdll-patch/arm64/README.md),
# then every <name>-patch/arm64/NNNN-*.patch in file-name order across the folders (ties by
# folder), so the numbers order them. Any other name there stops the build: none is skipped.
for p in "$REPO"/*-patch/arm64/*.patch; do
  case $p in
    "$REPO"/ntdll-patch/arm64/steamclient.patch|"$REPO"/*-patch/arm64/[0-9][0-9][0-9][0-9]-*.patch) ;;
    *) die "${p#"$REPO"/}: Wine patches in */arm64/ are named NNNN-<name>.patch" ;;
  esac
done
wine_patches=("$REPO/ntdll-patch/arm64/steamclient.patch")
while IFS=$'\t' read -r _ _ p; do wine_patches+=("$p"); done < <(
  for p in "$REPO"/*-patch/arm64/[0-9][0-9][0-9][0-9]-*.patch; do
    [ ! -f "$p" ] || printf '%s\t%s\t%s\n' "$(basename "$p")" "${p#"$REPO"/}" "$p"
  done | LC_ALL=C sort -t$'\t' -k1,1 -k2,2)
wine_configure_patches=""
for p in "${wine_patches[@]}"; do
  step "applying ${p#"$REPO"/}"
  GIT_CEILING_DIRECTORIES="$SRC" git -C "$SRC/wine" apply --whitespace=nowarn "$p" || die "${p#"$REPO"/} does not apply to Wine"
  # Configure only reruns when its arguments change; a patch to it is one of them.
  if grep -qE '^\+\+\+ b/(configure|configure\.ac|aclocal\.m4)$' "$p"; then
    wine_configure_patches="$wine_configure_patches $(sha256 "$p")"
  fi
done

# Compiled-in install prefixes are only used relative to each other at run time, so they name a
# root-owned path that exists on no user's Mac; source and build paths are mapped away. No
# shipped file then carries this machine's paths (checked after assembly).
INSTALL_PREFIX=/opt/bridgeplay-arm64
PREFIX_MAP="-ffile-prefix-map=$SRC/=src/ -ffile-prefix-map=$BUILD/=build/"
export MACOSX_DEPLOYMENT_TARGET=$MACOS_FLOOR
lock_take

# ── GnuTLS and SDL2 ─────────────────────────────────────────────────────
# Staged under an unused prefix like Wine's (DESTDIR), so no build path is compiled in. Wine is
# pointed at them below and loads them from the bundle at run time.
DEPS=$BUILD/deps
DEPS_PREFIX=$INSTALL_PREFIX/deps
DEPS_ROOT=$DEPS/install$DEPS_PREFIX
deps_stamp="$GMP_SHA256 $LIBTASN1_SHA256 $NETTLE_SHA256 $GNUTLS_SHA256 $SDL2_SHA256 $MACOS_FLOOR"
for p in $SDL2_PATCHES; do deps_stamp="$deps_stamp $(sha256 "$REPO/winemac-patch/$p.patch")"; done
if [ "$(cat "$DEPS/.stamp" 2>/dev/null)" != "$deps_stamp" ]; then
  rm -rf "$DEPS" && mkdir -p "$DEPS"
  for t in "gmp-$GMP_VERSION.tar.xz" "libtasn1-$LIBTASN1_VERSION.tar.gz" "nettle-$NETTLE_VERSION.tar.gz" \
  "gnutls-$GNUTLS_VERSION.tar.xz" \
    "SDL2-$SDL2_VERSION.tar.gz"; do
    tar -xf "$DL/$t" -C "$DEPS"
  done
  # autotools <dir> <configure args...>: configure, build and stage one release tree.
  autotools() {
    local dir=$DEPS/$1
    shift
    step "building $(basename "$dir")"
    (cd "$dir" && ./configure --prefix="$DEPS_PREFIX" --build=aarch64-apple-darwin \
        --host=aarch64-apple-darwin --enable-shared --disable-static CC="clang -arch arm64" \
        CFLAGS="-O2 $PREFIX_MAP" CPPFLAGS="-I$DEPS_ROOT/include" LDFLAGS="-L$DEPS_ROOT/lib -Wl,-headerpad_max_install_names" \
        PKG_CONFIG_LIBDIR=/nonexistent "$@" >configure.out 2>&1 \
      && make -j"$JOBS" >make.out 2>&1 && make install DESTDIR="$DEPS/install" >install.out 2>&1) \
      || { tail -30 "$dir"/*.out; die "$(basename "$dir") failed ($dir)"; }
    # Staged libraries are named by their prefix, which doesn't exist here: name them by their
    # staged paths so the next configure's test programs run (the bundle renames them again).
    # Keep each library's own name (libnettle.9.dylib, not the file it links to), so every
    # library that links it records one name. strip -S drops the object paths of the debug map.
    local f dep
    for f in "$DEPS_ROOT"/lib/*.dylib; do
      [ ! -L "$f" ] || continue
      strip -S "$f" 2>/dev/null || die "cannot strip $f"
      dep=$(otool -D "$f" | sed -n 2p)
      case $dep in
        "$DEPS_PREFIX"/*) install_name_tool -id "$DEPS/install$dep" "$f" 2>/dev/null \
          || die "cannot rename $f" ;;
      esac
      while read -r dep; do
        case $dep in
          "$DEPS_PREFIX"/*) install_name_tool -change "$dep" "$DEPS/install$dep" "$f" 2>/dev/null \
            || die "cannot relink $f" ;;
        esac
      done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
      codesign --force --sign - "$f" 2>/dev/null || die "cannot sign $f"
    done
  }
  autotools "gmp-$GMP_VERSION"
  autotools "libtasn1-$LIBTASN1_VERSION" --disable-doc --disable-valgrind-tests
  autotools "nettle-$NETTLE_VERSION" --disable-documentation --disable-openssl --enable-fat
  # Only what schannel needs: no tools, PKCS#11, IDN, TPM or certificate compression. Wine's
  # crypt32 checks certificates against the macOS trust settings, not GnuTLS.
  autotools "gnutls-$GNUTLS_VERSION" --with-included-unistring \
    --without-p11-kit --without-idn --without-tpm --without-tpm2 --without-zlib \
    --without-brotli --without-zstd --without-leancrypto --disable-nls --disable-tools \
    --disable-doc --disable-manpages --disable-tests --disable-cxx \
    --disable-libdane LIBTASN1_CFLAGS="-I$DEPS_ROOT/include" LIBTASN1_LIBS="-L$DEPS_ROOT/lib -ltasn1" \
    NETTLE_CFLAGS="-I$DEPS_ROOT/include" NETTLE_LIBS="-L$DEPS_ROOT/lib -lnettle" \
    HOGWEED_CFLAGS="-I$DEPS_ROOT/include" HOGWEED_LIBS="-L$DEPS_ROOT/lib -lhogweed" \
    GMP_CFLAGS="-I$DEPS_ROOT/include" GMP_LIBS="-L$DEPS_ROOT/lib -lgmp"
  # The WineCX engine's libSDL2 recipe (docs/WINECX.md, Controllers), for arm64.
  step "building SDL2-$SDL2_VERSION"
  for p in $SDL2_PATCHES; do
    patch -d "$DEPS/SDL2-$SDL2_VERSION" -p1 -s -N <"$REPO/winemac-patch/$p.patch" \
      || die "winemac-patch/$p.patch does not apply to SDL2"
  done
  { cmake -S "$DEPS/SDL2-$SDL2_VERSION" -B "$DEPS/sdl2-build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_FLOOR" \
      -DCMAKE_INSTALL_PREFIX="$DEPS_PREFIX" -DCMAKE_C_FLAGS="$PREFIX_MAP" \
      -DCMAKE_OBJC_FLAGS="$PREFIX_MAP" -DSDL_STATIC=OFF -DSDL_TEST=OFF \
    && cmake --build "$DEPS/sdl2-build" -j "$JOBS" \
    && DESTDIR="$DEPS/install" cmake --install "$DEPS/sdl2-build"; } >"$DEPS/sdl2.out" 2>&1 \
    || { tail -30 "$DEPS/sdl2.out"; die "SDL2 failed ($DEPS/sdl2.out)"; }
  echo "$deps_stamp" > "$DEPS/.stamp"
fi

# ── Media stack (optional) ──────────────────────────────────────────────
# scripts/build-arm64-media.sh <dir> leaves in <dir>: wine-configure.args (one Wine configure
# argument per line; --with-gstreamer or --with-ffmpeg drops the --without- default), root/
# (copied into the CrossOver root; its Mach-O files link only the system and the bundle),
# source/ (the corresponding source, packed as media/) and SOURCES.txt (lines for SOURCES.txt).
MEDIA=$BUILD/media MEDIA_SCRIPT=$REPO/scripts/build-arm64-media.sh
case ${ARM64_ENGINE_MEDIA:-auto} in
  0) MEDIA="" ;;
  1) [ -f "$MEDIA_SCRIPT" ] || die "ARM64_ENGINE_MEDIA=1 but there is no scripts/build-arm64-media.sh" ;;
  auto) [ -f "$MEDIA_SCRIPT" ] || MEDIA="" ;;
  *) die "ARM64_ENGINE_MEDIA is 0, 1 or unset" ;;
esac
media_args=()
if [ -n "$MEDIA" ]; then
  step "building the media stack (scripts/build-arm64-media.sh)"
  mkdir -p "$MEDIA"
  media_sources=""
  if [ "$PACKAGED" = 1 ]; then media_sources=$REPO/media; fi
  JOBS=$JOBS REPO=$REPO ARM64_MEDIA_SOURCES=$media_sources ARM64_ENGINE_CACHE=$CACHE bash "$MEDIA_SCRIPT" "$MEDIA" \
    || die "scripts/build-arm64-media.sh failed"
  for f in wine-configure.args root source SOURCES.txt; do
    [ -e "$MEDIA/$f" ] || die "scripts/build-arm64-media.sh left no $f in $MEDIA"
  done
  while IFS= read -r a; do [ -z "$a" ] || media_args+=("$a"); done <"$MEDIA/wine-configure.args"
fi

# ── Wine ────────────────────────────────────────────────────────────────
# Mach9's arm64 recipe with GnuTLS, SDL2 and the media stack as the only optional libraries:
# DXMT is the only Direct3D path, and no library is found on the build host by accident (the
# checks after the install prove it).
WINE_BUILD=$BUILD/wine
WINE_STAGE=$BUILD/wine-install
WINE_DEST=$WINE_STAGE$INSTALL_PREFIX
wine_config=(--prefix="$INSTALL_PREFIX"
  "--enable-archs=arm64ec,aarch64,i386" --disable-tests
  --without-x --without-wayland --without-vulkan --without-opengl
  --without-cups --without-sane
  --without-capi --without-pcap --without-usb --without-v4l2 --without-krb5
  --with-freetype --with-gnutls --with-sdl --with-mingw="$MINGW/bin/clang"
  GNUTLS_CFLAGS="-I$DEPS_ROOT/include" GNUTLS_LIBS="-L$DEPS_ROOT/lib -lgnutls"
  SDL2_CFLAGS="-I$DEPS_ROOT/include/SDL2" SDL2_LIBS="-L$DEPS_ROOT/lib -lSDL2"
  CODESIGN_IDENTITY=- PROVISIONING_PROFILE= CC="clang -arch arm64"
  CFLAGS="-O2 $PREFIX_MAP" CROSSCFLAGS="-O2 $PREFIX_MAP")
for m in gstreamer ffmpeg; do
  for a in ${media_args[@]+"${media_args[@]}"}; do
    [ "$a" != "--with-$m" ] || continue 2
  done
  wine_config+=("--without-$m")
done
wine_config+=(${media_args[@]+"${media_args[@]}"})
# A tree configured with other arguments, or a configure patch, starts over.
wine_stamp="${wine_config[*]}$wine_configure_patches"
if [ "$(cat "$WINE_BUILD/.configure-args" 2>/dev/null)" != "$wine_stamp" ]; then
  rm -rf "$WINE_BUILD"
fi
mkdir -p "$WINE_BUILD"
if [ ! -f "$WINE_BUILD/Makefile" ]; then
  step "configuring Wine"
  (cd "$WINE_BUILD" && PATH="$PATH:$MINGW/bin" "$SRC/wine/configure" "${wine_config[@]}" \
    >"$WINE_BUILD/configure.out")
  echo "$wine_stamp" > "$WINE_BUILD/.configure-args"
  # FreeType, GnuTLS and SDL2 are loaded by name at run time; point Wine at the bundle's copies
  # (dyld resolves @loader_path in dlopen against the calling module, in lib/wine/aarch64-unix).
  # SDL2 sits in lib/, where the run script looks for it (np_pad_mappings).
  sed -i '' -e 's|^#define SONAME_LIBFREETYPE "\(libfreetype[^"]*\)"|#define SONAME_LIBFREETYPE "@loader_path/../../external/\1"|' \
    -e 's|^#define SONAME_LIBGNUTLS "\(libgnutls[^"]*\)"|#define SONAME_LIBGNUTLS "@loader_path/../../external/\1"|' \
    -e 's|^#define SONAME_LIBSDL2 "\(libSDL2[^"]*\)"|#define SONAME_LIBSDL2 "@loader_path/../../\1"|' \
    "$WINE_BUILD/include/config.h"
fi
for l in 'LIBFREETYPE "@loader_path/../../external/' 'LIBGNUTLS "@loader_path/../../external/' \
  'LIBSDL2 "@loader_path/../../libSDL2'; do
  grep -qF "#define SONAME_$l" "$WINE_BUILD/include/config.h" || die "config.h has no relocated SONAME_${l%% *}"
done
step "building Wine ($JOBS jobs)"
make -C "$WINE_BUILD" -j"$JOBS" PATH="$PATH:$MINGW/bin" >"$WINE_BUILD/make.out" 2>&1 \
  || { tail -40 "$WINE_BUILD/make.out"; die "Wine build failed ($WINE_BUILD/make.out)"; }
rm -rf "$WINE_STAGE"
make -C "$WINE_BUILD" install-lib DESTDIR="$WINE_STAGE" PATH="$PATH:$MINGW/bin" >"$WINE_BUILD/install.out" 2>&1 \
  || { tail -40 "$WINE_BUILD/install.out"; die "Wine install failed"; }

# ── FEX ─────────────────────────────────────────────────────────────────
# Mach9's build-fex.sh trees: aarch64 PE (WOW64, i386 guests), ARM64EC PE (x86-64 guests) and
# the macOS unix half.
FEX_BUILD=$BUILD/fex
for target in wow64 arm64ec; do
  case $target in
    wow64) triple=aarch64-w64-mingw32 ;;
    arm64ec) triple=arm64ec-w64-mingw32 ;;
  esac
  step "building FEX $target"
  PATH="$PATH:$MINGW/bin" cmake -S "$SRC/FEX" -B "$FEX_BUILD/$target" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$SRC/FEX/Data/CMake/toolchain_mingw.cmake" \
    -DMINGW_TRIPLE="$triple" -DCMAKE_INSTALL_PREFIX="$INSTALL_PREFIX/fex" \
    -DCMAKE_INSTALL_LIBDIR=lib/wine/aarch64-windows \
    -DENABLE_LTO=False -DENABLE_ASSERTIONS=False -DENABLE_JEMALLOC_GLIBC_ALLOC=False \
    -DBUILD_TESTING=False -DTUNE_ARCH=generic -DTUNE_CPU=none -DRANGES_NATIVE=OFF \
    -DENABLE_CCACHE=OFF >/dev/null
  PATH="$PATH:$MINGW/bin" cmake --build "$FEX_BUILD/$target" -j "$JOBS" >/dev/null
done
step "building FEX unixlib"
cmake -S "$SRC/FEX/Source/Windows/UnixLib" -B "$FEX_BUILD/unixlib" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_FLOOR" \
  -DCMAKE_INSTALL_PREFIX="$INSTALL_PREFIX/fex" -DCMAKE_INSTALL_LIBDIR=lib/wine/aarch64-unix >/dev/null
cmake --build "$FEX_BUILD/unixlib" -j "$JOBS" >/dev/null
rm -rf "$FEX_BUILD/install"
for t in wow64 arm64ec unixlib; do
  # DESTDIR, not --prefix: some FEX install rules name CMAKE_INSTALL_PREFIX themselves.
  DESTDIR="$FEX_BUILD/install" cmake --install "$FEX_BUILD/$t" >/dev/null
done

lock_drop

# ── Assemble ────────────────────────────────────────────────────────────
step "assembling $BUNDLE_NAME"
rm -rf "$BUNDLE"
W=$ROOT/lib/wine
mkdir -p "$ROOT/bin" "$ROOT/lib/external" "$ROOT/share/licenses"
cp -R "$WINE_DEST/lib/wine" "$ROOT/lib/"
cp -R "$WINE_DEST/share/wine" "$ROOT/share/"
# CrossOver's names: the run script takes bin/wineserver-arm64 and the loader in wine.app.
cp "$WINE_DEST/bin/wineserver" "$ROOT/bin/wineserver-arm64"
ln -s ../lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine "$ROOT/bin/wine"
ln -s wineserver-arm64 "$ROOT/bin/wineserver"
# Development files: import libraries and the like.
find "$W" -type f \( -name '*.a' -o -name '*.def' \) -delete

FEXI=$FEX_BUILD/install$INSTALL_PREFIX/fex/lib/wine
for f in aarch64-windows/libarm64ecfex.dll aarch64-windows/libwow64fex.dll \
  aarch64-unix/libarm64ecfex.so aarch64-unix/libwow64fex.so; do
  [ -f "$FEXI/$f" ] || die "the FEX install has no $f"
  cp "$FEXI/$f" "$W/$f"
done
# Wine loads the x86-64 emulator as xtajit64.dll and the i386 one as xtajit.dll.
cp "$W/aarch64-windows/libarm64ecfex.dll" "$W/aarch64-windows/xtajit64.dll"
cp "$W/aarch64-windows/libwow64fex.dll" "$W/aarch64-windows/xtajit.dll"

# DXMT the way the other free engines lay it out (FreeEngine.installRenderer, docs/DXMT.md):
# the winemetal pair in lib/wine, the D3D DLLs in lib/notproton-backends/dxmt/<arch> with the
# 16 bytes of Wine's builtin marker at 0x40 overwritten by a DOS stub, since the run script
# copies them into the prefix as natives and Wine swaps a marked DLL for its own builtin.
DXMT_DIR=$ROOT/lib/notproton-backends/dxmt
for arch in aarch64-windows i386-windows; do
  mkdir -p "$DXMT_DIR/$arch"
  for f in "$DXMT/$arch/"*.dll; do
    name=$(basename "$f")
    if [ "$name" = winemetal.dll ]; then cp "$f" "$W/$arch/"; continue; fi
    cp "$f" "$DXMT_DIR/$arch/$name"
    [ "$(dd if="$f" bs=1 skip=64 count=17 2>/dev/null | od -An -tx1 | tr -d ' \n')" \
      = 57696e65206275696c74696e20444c4c00 ] || die "$arch/$name has no Wine builtin marker"
    printf '\x0e\x1f\xba\x0e\x00\xb4\x09\xcd\x21\xb8\x01\x4c\xcd\x21\x90\x90' \
      | dd of="$DXMT_DIR/$arch/$name" bs=1 seek=64 conv=notrunc 2>/dev/null
  done
done
cp "$DXMT/aarch64-unix/winemetal.so" "$W/aarch64-unix/"
# The run script turns on WINEMSYNC for an engine carrying this marker; this Wine has msync.
: > "$ROOT/.notproton-msync"

# FreeType and the Homebrew libraries it links, with their references rewritten to the
# bundle's own copies (Wine dlopens it through the patched SONAME_LIBFREETYPE).
EXT=$ROOT/lib/external
bundled_kegs=""
bundle_dylib() {
  local src=$1 name dep real keg from
  name=$(basename "$src")
  [ ! -e "$EXT/$name" ] || return 0
  real=$(realpath "$src")
  cp "$real" "$EXT/$name"
  chmod u+w "$EXT/$name"
  install_name_tool -id "@loader_path/$name" "$EXT/$name" 2>/dev/null
  if [[ $real == */Cellar/* ]]; then
    keg=${real#*/Cellar/}
    keg="${keg%%/*}:$(echo "$keg" | cut -d/ -f2)"
    # One keg can ship several dylibs (brotli: dec + common); list it once.
    case " $bundled_kegs " in *" $keg "*) ;; *) bundled_kegs="$bundled_kegs $keg" ;; esac
  fi
  while read -r dep; do
    case $dep in
      /opt/homebrew/*|/usr/local/*) from=$dep ;;
      # Libraries built above, by their staged paths.
      "$DEPS_ROOT"/*) from=$dep ;;
      # A keg's own libraries, found next to the one that links them.
      @rpath/*|@loader_path/*) from=$(dirname "$real")/$(basename "$dep") ;;
      *) continue ;;
    esac
    bundle_dylib "$from"
    install_name_tool -change "$dep" "@loader_path/$(basename "$dep")" "$EXT/$name" 2>/dev/null
  done < <(otool -L "$real" | tail -n +2 | awk '{print $1}' | grep -vx "$(otool -D "$real" | tail -n 1)")
}
bundle_dylib "$FREETYPE_PREFIX/lib/libfreetype.6.dylib"
# GnuTLS and the Nettle and GMP libraries it links, the same way (SONAME_LIBGNUTLS).
bundle_dylib "$DEPS_ROOT/lib/$(sed -n 's|^#define SONAME_LIBGNUTLS "@loader_path/../../external/\([^"]*\)"$|\1|p' \
  "$WINE_BUILD/include/config.h")"
# SDL2 in lib/, as in the WineCX engine: winebus.so loads it (SONAME_LIBSDL2), and the run
# script checks there whether it reads SDL_GAMECONTROLLERCONFIG_FILE.
cp -L "$DEPS_ROOT/lib/libSDL2-2.0.0.dylib" "$ROOT/lib/"
install_name_tool -id @loader_path/libSDL2-2.0.0.dylib "$ROOT/lib/libSDL2-2.0.0.dylib" 2>/dev/null

# wine-mono and Gecko where Wine looks for them, so no prefix needs their installers.
mkdir -p "$ROOT/share/wine/mono" "$ROOT/share/wine/gecko"
tar -xJf "$DL/$MONO_TARBALL" -C "$ROOT/share/wine/mono"
for a in x86 x86_64; do tar -xJf "$DL/wine-gecko-$GECKO_VERSION-$a.tar.xz" -C "$ROOT/share/wine/gecko"; done
for d in mono/wine-mono-$MONO_VERSION gecko/wine-gecko-$GECKO_VERSION-x86 gecko/wine-gecko-$GECKO_VERSION-x86_64; do
  [ -d "$ROOT/share/wine/$d" ] || die "unpacking left no share/wine/$d"
done

# The media stack, then Wine's unix modules (winegstreamer.so, winedmo.so) pointed at the
# bundle's copies of whatever they link by a build-time name.
[ -z "$MEDIA" ] || cp -R "$MEDIA/root/." "$ROOT/"
for f in "$W"/aarch64-unix/*.so; do
  while read -r dep; do
    name=$(basename "$dep")
    case $dep in
      /usr/lib/*|/System/*) continue ;;
      @rpath/*) [ -f "$EXT/$name" ] || continue ;;
      /*) ;;
      *) continue ;;
    esac
    [ -f "$EXT/$name" ] || die "lib/wine/aarch64-unix/$(basename "$f") links $dep, which lib/external lacks"
    install_name_tool -change "$dep" "@loader_path/../../external/$name" "$f" 2>/dev/null
  done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
  # Search paths into the build tree (a -Wl,-rpath in a library's link flags) go too.
  while read -r rp; do
    case $rp in @loader_path*|@executable_path*) ;; *) install_name_tool -delete_rpath "$rp" "$f" 2>/dev/null ;; esac
  done < <(otool -l "$f" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }')
done

# Licences.
L=$ROOT/share/licenses
mkdir -p "$L/wine" "$L/fex" "$L/dxmt" "$L/llvm-mingw-runtime"
cp "$SRC/wine/LICENSE" "$SRC/wine/COPYING.LIB" "$L/wine/"
cp "$DL/dxmt-LICENSE" "$L/dxmt/LICENSE"
# FEX and the externals compiled into the staged files (Mach9 build-fex.sh LICENSES).
while IFS='=' read -r dest from; do
  case $from in
    notice:*) sed -n '1,/^====*\*\/$/p' "$SRC/FEX/${from#notice:}" > "$L/fex/$dest" ;;
    *) cp "$SRC/FEX/$from" "$L/fex/$dest" ;;
  esac
done <<'EOF'
fex.txt=LICENSE
cephes.txt=External/cephes/LICENSE
fmt.txt=External/fmt/LICENSE
range-v3.txt=External/range-v3/LICENSE.txt
rpmalloc.txt=External/rpmalloc/LICENSE
softfloat.txt=notice:External/SoftFloat-3e/include/SoftFloat-3e/softfloat.h
tiny-json.txt=External/tiny-json/LICENSE
unordered_dense.txt=External/unordered_dense/LICENSE
xxhash.txt=External/xxhash/LICENSE
EOF
cp "$MINGW/LICENSE.TXT" "$L/llvm-mingw-runtime/LICENSE.TXT"
for kv in $bundled_kegs; do
  keg=${kv%%:*}
  mkdir -p "$L/$keg"
  for f in "$(brew --prefix "$keg")"/{LICENSE,LICENSE.TXT,LICENSE.md,COPYING}; do
    [ ! -f "$f" ] || cp "$f" "$L/$keg/"
  done
  ls "$L/$keg"/* >/dev/null 2>&1 || die "no licence file in the $keg keg"
done
mkdir -p "$L/gnutls" "$L/libtasn1" "$L/nettle" "$L/gmp" "$L/sdl2" "$L/wine-mono" "$L/wine-gecko"
cp "$DEPS/gnutls-$GNUTLS_VERSION"/{COPYING,COPYING.LESSERv2} "$L/gnutls/"
cp "$DEPS/libtasn1-$LIBTASN1_VERSION"/{COPYING,COPYING.LESSERv2} "$L/libtasn1/"
cp "$DEPS/nettle-$NETTLE_VERSION"/{COPYINGv2,COPYINGv3,COPYING.LESSERv3} "$L/nettle/"
cp "$DEPS/gmp-$GMP_VERSION"/{COPYINGv2,COPYINGv3,COPYING.LESSERv3} "$L/gmp/"
cp "$DEPS/SDL2-$SDL2_VERSION/LICENSE.txt" "$L/sdl2/"
# wine-mono's and Gecko's binary packages carry no licence texts; their source packages do.
ADDON_LIC=$BUILD/addon-licenses
if [ "$(cat "$ADDON_LIC/.stamp" 2>/dev/null)" != "$MONO_SRC_SHA256 $GECKO_SRC_SHA256" ]; then
  step "extracting the wine-mono and Gecko licences"
  rm -rf "$ADDON_LIC" && mkdir -p "$ADDON_LIC"
  # Every component's licence, three folders deep, without the build toolchain and tests.
  mono_licenses=()
  while IFS= read -r f; do mono_licenses+=("$f"); done < <(tar -tJf "$DL/wine-mono-$MONO_VERSION-src.tar.xz" \
    | grep -E '^[^/]+/([^/]+/){0,3}(LICENSE|COPYING)[^/]*$' | grep -vE '/llvm-mingw-|/tests?/|/external/')
  tar -xJf "$DL/wine-mono-$MONO_VERSION-src.tar.xz" -C "$ADDON_LIC" "${mono_licenses[@]}"
  tar -xJf "$DL/wine-gecko-$GECKO_VERSION-src.tar.xz" -C "$ADDON_LIC" "wine-gecko-$GECKO_VERSION/LICENSE" \
    "wine-gecko-$GECKO_VERSION/LEGAL" "wine-gecko-$GECKO_VERSION/toolkit/content/license.html"
  echo "$MONO_SRC_SHA256 $GECKO_SRC_SHA256" > "$ADDON_LIC/.stamp"
fi
cp -R "$ADDON_LIC/wine-mono-$MONO_VERSION/." "$L/wine-mono/"
cp -R "$ADDON_LIC/wine-gecko-$GECKO_VERSION/." "$L/wine-gecko/"
[ -f "$L/wine-mono/COPYING" ] && [ -f "$L/wine-gecko/LICENSE" ] || die "no wine-mono or Gecko licence"
wine_patch_list=""
for p in "${wine_patches[@]}"; do wine_patch_list="$wine_patch_list ${p#"$REPO"/}"; done
cat > "$ROOT/share/licenses/SOURCES.txt" <<EOF
Bridgeplay ARM64 engine $ENGINE_BUILD. Corresponding source:
  Wine (LGPL-2.1-or-later)  $WINE_REPO/tree/$WINE_COMMIT
                            plus Bridgeplay's patches:$wine_patch_list
  FEX (MIT)                 $FEX_REPO/tree/$FEX_COMMIT
  DXMT (LGPL-2.1-or-later)  https://github.com/3Shain/dxmt/tree/$DXMT_COMMIT ($DXMT_TARBALL)
  GnuTLS $GNUTLS_VERSION (LGPL-2.1-or-later, with its included libunistring)  $GNUTLS_URL
  libtasn1 $LIBTASN1_VERSION (LGPL-2.1-or-later)  $LIBTASN1_URL
  Nettle $NETTLE_VERSION (LGPL-3.0-or-later or GPL-2.0-or-later)  $NETTLE_URL
  GMP $GMP_VERSION (LGPL-3.0-or-later or GPL-2.0-or-later)  $GMP_URL
  SDL $SDL2_VERSION (zlib)    $SDL2_URL plus Bridgeplay's winemac-patch/sdl2-*.patch
  wine-mono $MONO_VERSION (MIT, LGPL, GPL with exceptions, MS-PL, zlib; see wine-mono/COPYING)
                            $MONO_URL/wine-mono-$MONO_VERSION-src.tar.xz
  Wine Gecko $GECKO_VERSION (MPL-2.0 and others; see wine-gecko/)
                            $GECKO_URL/wine-gecko-$GECKO_VERSION-src.tar.xz
  Build recipe (zlib)       $MACH9_REPO/tree/$MACH9_COMMIT
  Bundled Homebrew kegs:   $bundled_kegs
EOF
[ -z "$MEDIA" ] || cat "$MEDIA/SOURCES.txt" >> "$ROOT/share/licenses/SOURCES.txt"
cat >> "$ROOT/share/licenses/SOURCES.txt" <<EOF
All of it, with the patches and the build script: $SOURCE_NAME.tar.xz, published next to
the engine archive.
EOF

cat > "$BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.bridgeplay.engine.arm64</string>
<key>CFBundleName</key><string>Bridgeplay ARM64</string>
<key>CFBundleShortVersionString</key><string>$ENGINE_VERSION</string>
<key>CFBundleVersion</key><string>$ENGINE_BUILD</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF

# ── Checks ──────────────────────────────────────────────────────────────
step "checking the bundle"
for f in aarch64-unix/wine.app/Contents/MacOS/wine aarch64-unix/ntdll.so aarch64-windows/ntdll.dll \
  aarch64-windows/xtajit64.dll aarch64-windows/xtajit.dll aarch64-windows/d3d11.dll \
  aarch64-windows/winemetal.dll aarch64-unix/winemetal.so i386-windows/ntdll.dll; do
  [ -f "$W/$f" ] || die "the bundle has no lib/wine/$f"
done
cmp -s "$DXMT/aarch64-windows/d3d11.dll" "$W/aarch64-windows/d3d11.dll" && die "lib/wine has DXMT's d3d11.dll"
[ -f "$DXMT_DIR/aarch64-windows/d3d11.dll" ] && [ -f "$DXMT_DIR/i386-windows/d3d11.dll" ] || die "no DXMT backend"
# What Wine dlopens by path (FreeType, GnuTLS, SDL2) is where config.h says.
while read -r so; do
  [ -f "$W/aarch64-unix/${so#@loader_path/}" ] || die "Wine loads $so from lib/wine/aarch64-unix; the bundle lacks it"
done < <(sed -n 's|^#define SONAME_[A-Z0-9_]* "\(@loader_path/[^"]*\)"$|\1|p' "$WINE_BUILD/include/config.h")
grep -q 'SDL support not compiled in' "$W/aarch64-unix/winebus.so" && die "winebus.so was built without SDL"
macho=$(find "$ROOT" -type f -exec sh -c 'for f; do if file -b "$f" | grep -q "^Mach-O"; then echo "$f"; fi; done' sh {} +)
# Every Mach-O file links only the system and files in the bundle: Wine's own modules by
# @rpath, everything else (lib/external, libSDL2, the media stack) by @loader_path.
bad=0
while IFS= read -r f; do
  id=$(otool -D "$f" | sed -n 2p)
  while read -r dep; do
    [ "$dep" != "$id" ] || continue
    case $dep in
      /usr/lib/*|/System/*) ;;
      @rpath/*) [[ $f == "$W"/* ]] || { echo "  ${f#"$ROOT"/} links $dep"; bad=1; } ;;
      @loader_path/*) [ -f "$(dirname "$f")/${dep#@loader_path/}" ] || { echo "  ${f#"$ROOT"/} links missing $dep"; bad=1; } ;;
      *) echo "  ${f#"$ROOT"/} links $dep"; bad=1 ;;
    esac
  done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
  while read -r rp; do
    case $rp in @loader_path*|@executable_path*) ;; *) echo "  ${f#"$ROOT"/} searches $rp"; bad=1 ;; esac
  done < <(otool -l "$f" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }')
done <<<"$macho"
[ "$bad" = 0 ] || die "the bundle is not self-contained"
# Anything install_name_tool touched needs a valid (ad hoc) signature again to load.
while IFS= read -r f; do
  case $f in */wine.app/*) continue ;; esac
  codesign --verify "$f" 2>/dev/null || codesign --force --sign - "$f"
done <<<"$macho"
dev_files=$(find "$ROOT" -name '*.a' -o -name '*.h')
[ -z "$dev_files" ] || die "development files left in the bundle"
leaks=$(grep -rlF -e "$HOME/" -e "$WORK/" "$ROOT" || true)
[ -z "$leaks" ] || { printf '  %s\n' "$leaks"; die "these files carry this machine's paths"; }

# ── Sign, archive, manifest ─────────────────────────────────────────────
signed=false notarized=false
if [ "$SIGN" = 1 ]; then
  sign_args=("$BUNDLE")
  [ "$NOTARIZE" = 0 ] || sign_args+=(--notarize)
  "$REPO/scripts/sign-arm64-loader.sh" "${sign_args[@]}"
  signed=true
  [ "$NOTARIZE" = 0 ] || notarized=true
fi

LOCK=${LOCK:-$OUT/.publish-lock}
lock_take
step "writing $ARCHIVE_NAME"
archive=$OUT/$ARCHIVE_NAME
(cd "$STAGE" && find "$BUNDLE_NAME" -mindepth 1 | LC_ALL=C sort > "$WORK/filelist")
COPYFILE_DISABLE=1 tar -cf - -C "$STAGE" --no-recursion --no-xattrs --uid 0 --gid 0 \
  --uname root --gname root -T "$WORK/filelist" | xz -T0 -9 > "$archive.part"
archive_sha=$(sha256 "$archive.part")

# ── Corresponding source ────────────────────────────────────────────────
# Every component's source at the commit or release the binaries come from, pristine, with the
# patches and this script that apply them, and SOURCES.txt mapping one to the other.
step "writing $SOURCE_NAME.tar.xz"
SS=$WORK/source-stage
SB=$SS/$SOURCE_NAME
rm -rf "$SS" && mkdir -p "$SB/scripts" "$SB/winemac-patch" "$SB/homebrew" \
  "$SB/libraries" "$SB/addons"
# archive_tree <checkout> <commit> <dir in SB> [skip glob]: the commit and its submodules.
archive_tree() {
  local dir=$1 commit=$2 dest=$3 skip=${4:-} sub sha
  if [ "$PACKAGED" = 1 ]; then
    cp -R "$REPO/$dest" "$SB/$dest"
    return
  fi
  git -C "$dir" archive --prefix="$dest/" "$commit" | tar -x -C "$SB"
  while read -r sub sha; do
    # shellcheck disable=SC2053 # skip is a glob
    if [ -n "$skip" ] && [[ $sub == $skip ]]; then continue; fi
    git -C "$dir/$sub" archive --prefix="$dest/$sub/" "$sha" | tar -x -C "$SB"
  done < <(git -C "$dir" submodule foreach --quiet --recursive "echo \"\$displaypath \$sha1\"")
}
archive_tree "$SRC/wine" "$WINE_COMMIT" wine
# FEX's test-binary submodules hold only prebuilt x86 test programs, nothing that is built.
archive_tree "$SRC/FEX" "$FEX_COMMIT" fex 'External/fex-*-bins'
archive_tree "$SRC/dxmt" "$DXMT_COMMIT" dxmt
# Keep the paths the build script resolves from the parent of scripts/.
for p in "${wine_patches[@]}"; do
  rel=${p#"$REPO"/}
  d=$SB/${rel%/*}
  mkdir -p "$d"
  cp "$p" "$d/"
  [ ! -f "$(dirname "$p")/README.md" ] || cp "$(dirname "$p")/README.md" "$d/"
  printf '%s\n' "$rel" >> "$SB/wine-patches.txt"
done
for p in $SDL2_PATCHES; do cp "$REPO/winemac-patch/$p.patch" "$SB/winemac-patch/"; done
for t in "gmp-$GMP_VERSION.tar.xz" "libtasn1-$LIBTASN1_VERSION.tar.gz" "nettle-$NETTLE_VERSION.tar.gz" \
  "gnutls-$GNUTLS_VERSION.tar.xz" \
  "SDL2-$SDL2_VERSION.tar.gz"; do
  cp "$DL/$t" "$SB/libraries/"
done
cp "$DL/wine-mono-$MONO_VERSION-src.tar.xz" "$DL/wine-gecko-$GECKO_VERSION-src.tar.xz" "$SB/addons/"
if [ -n "$MEDIA" ]; then
  mkdir -p "$SB/media"
  cp -R "$MEDIA/source/." "$SB/media/"
  cp "$MEDIA_SCRIPT" "$SB/scripts/"
fi
cp "$REPO/scripts/build-arm64-engine.sh" "$REPO/scripts/sign-arm64-loader.sh" "$SB/scripts/"
homebrew_lines=""
for kv in $bundled_kegs; do
  keg=${kv%%:*} version=${kv#*:}
  read -r stable url want < <(brew info --json=v2 "$keg" | python3 -I -c \
    'import json,sys; f=json.load(sys.stdin)["formulae"][0]; u=f["urls"]["stable"]; print(f["versions"]["stable"], u["url"], u["checksum"])')
  [ "$stable" = "${version%_*}" ] || die "the $keg keg is $version, its formula now builds $stable"
  name=$(basename "$url")
  case $name in "$keg"*) ;; *) name=$keg-$name ;; esac
  fetch "$name" "$url" "$want"
  cp "$DL/$name" "$SB/homebrew/"
  homebrew_lines="$homebrew_lines             homebrew/$name: $keg $version, $url, sha256 $want
"
done
cat > "$SB/SOURCES.txt" <<EOF
Corresponding source of the Bridgeplay ARM64 engine $ENGINE_BUILD ($ARCHIVE_NAME,
sha256 $archive_sha).

  wine/      Wine, LGPL-2.1-or-later: $WINE_REPO at $WINE_COMMIT.
             wine-patches.txt lists the paths from the archive root in git apply order.
  fex/       FEX, MIT: $FEX_REPO at $FEX_COMMIT, with its submodules at the commits it
             records (minus External/fex-*-bins, prebuilt x86 test programs).
  dxmt/      DXMT, LGPL-2.1-or-later: $DXMT_REPO at $DXMT_COMMIT with its submodules,
             the source of the unmodified binaries in $DXMT_TARBALL
             ($DXMT_URL, sha256 $DXMT_SHA256).
  libraries/ Release tarballs of the libraries built for lib/external and lib/:
             gmp-$GMP_VERSION.tar.xz: GMP, LGPL-3.0-or-later or GPL-2.0-or-later, $GMP_URL, sha256 $GMP_SHA256
             nettle-$NETTLE_VERSION.tar.gz: Nettle, LGPL-3.0-or-later or GPL-2.0-or-later, $NETTLE_URL, sha256 $NETTLE_SHA256
             libtasn1-$LIBTASN1_VERSION.tar.gz: libtasn1, LGPL-2.1-or-later, $LIBTASN1_URL, sha256 $LIBTASN1_SHA256
             gnutls-$GNUTLS_VERSION.tar.xz: GnuTLS, LGPL-2.1-or-later (its included libunistring
               too), $GNUTLS_URL, sha256 $GNUTLS_SHA256
             SDL2-$SDL2_VERSION.tar.gz: SDL, zlib, $SDL2_URL, sha256 $SDL2_SHA256,
               built with winemac-patch/sdl2-*.patch applied (patch -p1) in this order: $SDL2_PATCHES
  addons/    The source packages of wine-mono $MONO_VERSION (share/wine/mono, from
             $MONO_URL/$MONO_TARBALL, sha256 $MONO_SHA256) and Wine Gecko
             $GECKO_VERSION (share/wine/gecko, from $GECKO_URL/wine-gecko-$GECKO_VERSION-{x86,x86_64}.tar.xz,
             sha256 $GECKO_X86_SHA256 and $GECKO_X86_64_SHA256), both unmodified:
             wine-mono-$MONO_VERSION-src.tar.xz (sha256 $MONO_SRC_SHA256) and
             wine-gecko-$GECKO_VERSION-src.tar.xz (sha256 $GECKO_SRC_SHA256), from the same folders.
  homebrew/  Release tarballs of the Homebrew bottles copied into lib/external:
$homebrew_lines
EOF
if [ -n "$MEDIA" ]; then
  { echo "  media/     The media stack, built by scripts/build-arm64-media.sh:"; cat "$MEDIA/SOURCES.txt"; echo; } >> "$SB/SOURCES.txt"
fi
cat >> "$SB/SOURCES.txt" <<EOF
  scripts/   Run scripts/build-arm64-engine.sh --from-source --unsigned from this directory.
             It builds copies of wine/ and fex/ with local edits, then repacks the supplied
             trees. Commit IDs identify their upstream bases. Edit Wine before patching.
             DXMT, Mono and Gecko still use pinned release binaries. Those binaries and
             llvm-mingw and Meson need a download or ARM64_ENGINE_CACHE. Homebrew kegs are required.
             The toolchain is llvm-mingw $LLVM_MINGW_VERSION
             ($LLVM_MINGW_URL, sha256 $LLVM_MINGW_SHA256). Its build recipe follows
             Mach9 (zlib): $MACH9_REPO at $MACH9_COMMIT.

Patches and this archive are published by Bridgeplay, https://github.com/raymondchins/Bridgeplay.
EOF
source_archive=$OUT/$SOURCE_NAME.tar.xz
(cd "$SS" && find "$SOURCE_NAME" | LC_ALL=C sort > "$WORK/source-filelist")
COPYFILE_DISABLE=1 tar -cf - -C "$SS" --no-recursion --no-xattrs --uid 0 --gid 0 \
  --uname root --gname root -T "$WORK/source-filelist" | xz -T0 -9 > "$source_archive.part"
source_sha=$(sha256 "$source_archive.part")

manifest=$OUT/engine-manifest.json
{
  printf '{\n  "engine_build": "%s",\n  "version": "%s",\n' "$ENGINE_BUILD" "$ENGINE_VERSION"
  printf '  "bundle": "%s",\n  "compat_tool": "bridgeplay-proton-silicon",\n' "$BUNDLE_NAME"
  printf '  "display_name": "Bridgeplay ARM64 (FEX)",\n  "prefix_arch": "arm64",\n'
  printf '  "archive": "%s",\n  "archive_sha256": "%s",\n  "archive_bytes": %s,\n' \
    "$ARCHIVE_NAME" "$archive_sha" "$(stat -f %z "$archive.part")"
  printf '  "source_archive": "%s",\n  "source_sha256": "%s",\n  "source_bytes": %s,\n' \
    "$SOURCE_NAME.tar.xz" "$source_sha" "$(stat -f %z "$source_archive.part")"
  printf '  "installed_bytes": %s,\n' "$(( $(du -sk "$BUNDLE" | cut -f1) * 1024 ))"
  printf '  "signed": %s,\n  "notarized": %s,\n  "macos_floor": "%s",\n' "$signed" "$notarized" "$MACOS_FLOOR"
  # What the app pins (FreeEngineArm64), paths below the CrossOver root.
  printf '  "app_pins": {\n    "archive": "%s",\n' "$archive_sha"
  printf '    "loader": "%s",\n' "$(sha256 "$W/aarch64-unix/wine.app/Contents/MacOS/wine")"
  printf '    "loader_team": "%s",\n' "$(codesign -dvv "$W/aarch64-unix/wine.app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
  sep=""
  for f in lib/wine/aarch64-windows/libarm64ecfex.dll lib/wine/aarch64-windows/xtajit64.dll \
    lib/wine/aarch64-unix/winemetal.so lib/wine/aarch64-windows/ntdll.dll lib/wine/i386-windows/ntdll.dll; do
    printf '%s    "%s": "%s"' "$sep" "$f" "$(sha256 "$ROOT/$f")"; sep=$',\n'
  done
  printf '\n  },\n'
  printf '  "pins": {\n'
  printf '    "wine": {"repo": "%s", "commit": "%s", "patches": {' "$WINE_REPO" "$WINE_COMMIT"
  sep=""
  for p in "${wine_patches[@]}"; do
    key=$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${p#"$REPO"/}")
    printf '%s%s: "%s"' "$sep" "$key" "$(sha256 "$p")"; sep=", "
  done
  printf '}},\n'
  printf '    "fex": {"repo": "%s", "commit": "%s", "patches": {' "$FEX_REPO" "$FEX_COMMIT"
  printf '}},\n'
  printf '    "mach9": {"repo": "%s", "commit": "%s"},\n' "$MACH9_REPO" "$MACH9_COMMIT"
  printf '    "dxmt": {"version": "%s", "commit": "%s", "url": "%s", "sha256": "%s"},\n' \
    "$DXMT_VERSION" "$DXMT_COMMIT" "$DXMT_URL" "$DXMT_SHA256"
  printf '    "llvm_mingw": {"version": "%s", "url": "%s", "sha256": "%s"},\n' \
    "$LLVM_MINGW_VERSION" "$LLVM_MINGW_URL" "$LLVM_MINGW_SHA256"
  for kv in "gmp $GMP_VERSION $GMP_URL $GMP_SHA256" \
    "libtasn1 $LIBTASN1_VERSION $LIBTASN1_URL $LIBTASN1_SHA256" "nettle $NETTLE_VERSION $NETTLE_URL $NETTLE_SHA256" \
    "gnutls $GNUTLS_VERSION $GNUTLS_URL $GNUTLS_SHA256"; do
    read -r lib ver url want <<<"$kv"
    printf '    "%s": {"version": "%s", "url": "%s", "sha256": "%s"},\n' "$lib" "$ver" "$url" "$want"
  done
  printf '    "sdl2": {"version": "%s", "url": "%s", "sha256": "%s", "patches": {' "$SDL2_VERSION" "$SDL2_URL" "$SDL2_SHA256"
  sep=""
  for p in $SDL2_PATCHES; do
    printf '%s"winemac-patch/%s.patch": "%s"' "$sep" "$p" "$(sha256 "$REPO/winemac-patch/$p.patch")"; sep=", "
  done
  printf '}},\n'
  printf '    "wine_mono": {"version": "%s", "url": "%s/%s", "sha256": "%s", "source_sha256": "%s"},\n' \
    "$MONO_VERSION" "$MONO_URL" "$MONO_TARBALL" "$MONO_SHA256" "$MONO_SRC_SHA256"
  printf '    "wine_gecko": {"version": "%s", "x86_sha256": "%s", "x86_64_sha256": "%s", "source_sha256": "%s"},\n' \
    "$GECKO_VERSION" "$GECKO_X86_SHA256" "$GECKO_X86_64_SHA256" "$GECKO_SRC_SHA256"
  [ -z "$MEDIA" ] || printf '    "media": {"script": "scripts/build-arm64-media.sh", "sha256": "%s"},\n' "$(sha256 "$MEDIA_SCRIPT")"
  printf '    "homebrew": "%s"\n  },\n' "${bundled_kegs# }"
  printf '  "links": {'
  sep=""
  while IFS= read -r l; do
    printf '%s\n    "%s": "%s"' "$sep" "${l#"$BUNDLE"/}" "$(readlink "$l")"; sep=","
  done < <(find "$BUNDLE" -type l | LC_ALL=C sort)
  printf '\n  },\n  "files": {'
  sep=""
  while IFS= read -r f; do
    printf '%s\n    "%s": "%s"' "$sep" "${f#"$BUNDLE"/}" "$(sha256 "$f")"; sep=","
  done < <(find "$BUNDLE" -type f | LC_ALL=C sort)
  printf '\n  }\n}\n'
} > "$manifest.part"

# Withdraw the old manifest first and publish the validated one last.
python3 -I - "$archive" "$source_archive" "$manifest" <<'PY'
import json, os, sys, tempfile

paths = sys.argv[1:]
with open(paths[-1] + ".part") as stream:
    json.load(stream)
backup = tempfile.mkdtemp(dir=os.path.dirname(paths[-1]))
saved, published = [], []
try:
    for path in reversed(paths):
        if os.path.lexists(path):
            if os.path.isdir(path):
                raise IsADirectoryError(path)
            previous = os.path.join(backup, os.path.basename(path))
            os.replace(path, previous)
            saved.append((previous, path))
    for path in paths:
        os.replace(path + ".part", path)
        published.append(path)
except BaseException:
    for path in reversed(published):
        os.unlink(path)
    for previous, path in reversed(saved):
        os.replace(previous, path)
    raise
else:
    for previous, _ in saved:
        os.unlink(previous)
finally:
    os.rmdir(backup)
PY

step "done: $archive ($(du -h "$archive" | cut -f1), sha256 $archive_sha)"
step "manifest: $manifest (sha256 $(sha256 "$manifest"))"
lock_drop
