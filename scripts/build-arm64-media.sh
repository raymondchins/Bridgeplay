#!/bin/bash
# Builds the media stack of the arm64 engine (docs/ARM64-ENGINE.md, "Media"): GStreamer 1.28
# with Apple's VideoToolbox decoders (applemedia: H.264, HEVC, VP9 profile 0), the demuxers and
# parsers Wine's winegstreamer plays through, gst-libav on a decode-only LGPL FFmpeg 7.1 for
# the rest (AAC, MP3, WMV, WMA, VC-1, VP8, other VP9, MPEG-1/2, MPEG-4 Part 2, Opus, old AVI
# codecs), libvorbis for Vorbis (gst-libav leaves it out), and GLib. Wine links GStreamer
# (winegstreamer.so: Media Foundation and DirectShow) and FFmpeg (winedmo.so: Wine's FFmpeg
# demuxer for Media Foundation). Everything is LGPL or permissive; FFmpeg is configured without
# GPL, non-free parts or encoders, and the build stops otherwise.
#
#   scripts/build-arm64-media.sh <out-dir>
#
# Leaves in <out-dir>:
#   wine-configure.args  extra Wine configure arguments, one per line
#   root/                files for Contents/SharedSupport/CrossOver/: lib/external/*.dylib,
#                        lib/external/gstreamer-1.0/*.dylib (plugins), share/licenses/<part>/;
#                        unsigned, linking only /usr/lib, /System and @loader_path
#   source/              the release tarballs the binaries come from
#   SOURCES.txt          lines for the engine's SOURCES.txt files
# Everything is built with the prefix /opt/bridgeplay-arm64-media and installed with DESTDIR
# into <out-dir>/work, so no build path is compiled in. GStreamer finds its plugins next to
# libgstreamer-1.0 (dladdr), so lib/external/gstreamer-1.0 needs no environment variable.
# A second run with the same pins, deployment target and options reuses the finished parts.
#
# Env: ARM64_ENGINE_CACHE  a directory holding the tarballs below (directly, or in cache/ or
#                          any one subdirectory) to copy instead of downloading; also its
#                          localbin/ is searched for ninja
#      JOBS                parallel jobs (default: all cores)
#      MACOSX_DEPLOYMENT_TARGET  (default 27.0)

set -euo pipefail

# ── Pins ────────────────────────────────────────────────────────────────
# name|version|url|sha256|licence. libffi, pcre2 and proxy-libintl are the versions and
# hashes GLib's own subprojects/*.wrap pin. GStreamer and GLib hashes match the .sha256sum
# files published next to each tarball, libogg and libvorbis Xiph's SHA256SUMS.
GST=1.28.10
PINS="
meson|1.12.1|https://github.com/mesonbuild/meson/releases/download/1.12.1/meson-1.12.1.tar.gz|ab0a6ca09f8ef70c564c8241fb5a23957886a0b53fb58412b5e07eaf07dba743|Apache-2.0 (build tool, not shipped)
libffi|3.5.2|https://github.com/libffi/libffi/releases/download/v3.5.2/libffi-3.5.2.tar.gz|f3a3082a23b37c293a4fcd1053147b371f2ff91fa7ea1b2a52e335676bac82dc|MIT
pcre2|10.46|https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.46/pcre2-10.46.tar.bz2|15fbc5aba6beee0b17aecb04602ae39432393aba1ebd8e39b7cabf7db883299f|BSD-3-Clause
proxy-libintl|0.5|https://github.com/frida/proxy-libintl/archive/refs/tags/0.5.tar.gz|f7a1cbd7579baaf575c66f9d99fb6295e9b0684a28b095967cfda17857595303|LGPL-2.0-or-later
glib|2.88.4|https://download.gnome.org/sources/glib/2.88/glib-2.88.4.tar.xz|25fd169f3b2f91fe2391ad297883ce0fcf30c69fc789ffd1c9672d1332b1c5a8|LGPL-2.1-or-later
libogg|1.3.6|https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.xz|5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061|BSD-3-Clause
libvorbis|1.3.7|https://downloads.xiph.org/releases/vorbis/libvorbis-1.3.7.tar.xz|b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b|BSD-3-Clause
orc|0.4.44|https://gstreamer.freedesktop.org/src/orc/orc-0.4.44.tar.xz|4aeb97aea2b58224029dc2b23d7d064cfa990cb4fb8c4da440bcbe9c95bc5d2d|BSD-2-Clause
ffmpeg|7.1.6|https://ffmpeg.org/releases/ffmpeg-7.1.6.tar.xz|d1406dea139dba8b99409d78222272fe25fe30cc5dad7e11c70874f45e4ed17f|LGPL-2.1-or-later
gstreamer|$GST|https://gstreamer.freedesktop.org/src/gstreamer/gstreamer-$GST.tar.xz|041320e1889a998af84084546dbc4028d977727c4b9e247e67b6716dc0e597f8|LGPL-2.1-or-later
gst-plugins-base|$GST|https://gstreamer.freedesktop.org/src/gst-plugins-base/gst-plugins-base-$GST.tar.xz|b8794b37bf24ab961444a32e4584d80718ef46f6172b5894a1cff472703520ab|LGPL-2.1-or-later
gst-plugins-good|$GST|https://gstreamer.freedesktop.org/src/gst-plugins-good/gst-plugins-good-$GST.tar.xz|1d5b4eadb355abebc73007431040802697331f50800b301369dcdbe1435ecd80|LGPL-2.1-or-later
gst-plugins-bad|$GST|https://gstreamer.freedesktop.org/src/gst-plugins-bad/gst-plugins-bad-$GST.tar.xz|d1f977b31a955f2e4056bf76e4140aedb6514dd4ac6cf827677053b6778b37ae|LGPL-2.1-or-later
gst-plugins-ugly|$GST|https://gstreamer.freedesktop.org/src/gst-plugins-ugly/gst-plugins-ugly-$GST.tar.xz|4805392d6f87d745642ffab4ff65cfbb8fb2b99f973400e3ecea4efb3642f3b0|LGPL-2.1-or-later
gst-libav|$GST|https://gstreamer.freedesktop.org/src/gst-libav/gst-libav-$GST.tar.xz|0a1988dff6fee52a238544187c58a843091d054b2c93bcb559cb505153930153|LGPL-2.1-or-later
"

# FFmpeg: decoders only, for formats Apple's decoders don't cover plus software fallbacks for
# H.264/HEVC/AAC/MP3 (profiles VideoToolbox refuses). Demuxers are for winedmo and gst-libav.
FFMPEG_DECODERS=h264,hevc,mpeg1video,mpeg2video,mpeg4,h263,msmpeg4v1,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,wmv3image,vc1,vc1image,vp8,vp9,theora,mjpeg,cinepak,indeo2,indeo3,indeo4,indeo5,msvideo1,msrle,truemotion1,truemotion2,rawvideo,aac,mp1float,mp2float,mp3float,ac3,flac,vorbis,opus,wmav1,wmav2,wmapro,wmalossless,wmavoice,adpcm_ms,adpcm_ima_wav
FFMPEG_PARSERS=h264,hevc,mpegvideo,mpeg4video,h263,vc1,vp8,vp9,mjpeg,mpegaudio,aac,ac3,flac,vorbis,opus
FFMPEG_DEMUXERS=mov,avi,wav,asf,mpegps,mpegvideo,mpegts,mp3,matroska,ogg,flac,aac,ac3,h264,hevc
FFMPEG_BSFS=h264_mp4toannexb,hevc_mp4toannexb
FFMPEG_FILTERS=buffer,buffersink,abuffer,abuffersink,format,aformat,null,anull

# The plugins shipped (lib/external/gstreamer-1.0); the libraries they and Wine link follow.
# Wine itself creates decodebin, audioconvert, audioresample, videoconvert, videoflip,
# deinterlace and capsfilter; decodebin picks the rest by rank (vtdec_hw over avdec_*).
PLUGINS="coreelements typefindfunctions playback audioconvert audioresample videoconvertscale ogg vorbis
  isomp4 avi matroska audioparsers wavparse id3demux deinterlace videofilter
  applemedia videoparsersbad mpegpsdemux mpegtsdemux asf libav"
# What winegstreamer.so and winedmo.so link (Wine's configure checks).
GST_PKGS="gstreamer-1.0 gstreamer-video-1.0 gstreamer-audio-1.0 gstreamer-tag-1.0"
FFMPEG_PKGS="libavutil libavformat libavcodec"

PREFIX=/opt/bridgeplay-arm64-media

# ── Paths and tools ─────────────────────────────────────────────────────
[ $# = 1 ] && [ -n "$1" ] || { echo "usage: $0 <out-dir>" >&2; exit 2; }
die() { echo "==> media error: $*" >&2; exit 1; }
step() { echo "==> media: $*"; }
[ "$(uname -m)" = arm64 ] || die "build on an Apple Silicon Mac"

# Compiler flags, Meson's native file and the FFmpeg sed expression embed this path.
case $1 in
  /*) OUT=$1 ;;
  *) OUT=$PWD/$1 ;;
esac
case $OUT in
  *[!a-zA-Z0-9_./-]*) die "unsupported media output path: use only letters, digits, /, _, . and -" ;;
esac
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
CACHE=${ARM64_ENGINE_CACHE:-}
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-27.0}
WORK=$OUT/work DL=$OUT/downloads
SRC=$WORK/src BUILD=$WORK/build STAGE=$WORK/stage TOOLS=$WORK/bin
SYS=$STAGE$PREFIX
mkdir -p "$DL" "$SRC" "$BUILD" "$STAGE" "$TOOLS"

sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
pin() { echo "$PINS" | awk -F'|' -v n="$1" -v f="$2" '$1 == n { print $f }'; }
tarball() { basename "$(pin "$1" 3)" | sed "s/^0\.5\.tar\.gz$/proxy-libintl-0.5.tar.gz/"; }

# Tools from the caller's PATH, then a clean PATH, so nothing from Homebrew (its pkg-config
# files, CMake packages, glib tools) is found by accident.
PYTHON=$(command -v python3) || die "python3 not found"
NINJA=$(command -v ninja || true)
[ -n "$NINJA" ] || [ -z "$CACHE" ] || [ ! -x "$CACHE/localbin/ninja" ] || NINJA=$CACHE/localbin/ninja
[ -n "$NINJA" ] || die "ninja not found"
HOST_PKG_CONFIG=$(command -v pkg-config || command -v pkgconf) || die "pkg-config (pkgconf) not found"
BISON=$(brew --prefix bison 2>/dev/null)/bin/bison
[ -x "$BISON" ] || die "bison not found (brew install bison)"
for t in make clang install_name_tool codesign otool strip flex xz curl; do
  command -v "$t" >/dev/null || die "$t not found"
done
ln -sf "$PYTHON" "$TOOLS/python3"
ln -sf "$NINJA" "$TOOLS/ninja"
ln -sf "$BISON" "$TOOLS/bison"
# --define-prefix: every .pc file under work/stage resolves to where it really is.
printf '#!/bin/sh\nexec "%s" --define-prefix "$@"\n' "$HOST_PKG_CONFIG" > "$TOOLS/pkg-config"
chmod +x "$TOOLS/pkg-config"
export PATH="$TOOLS:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG="$TOOLS/pkg-config" PKG_CONFIG_LIBDIR="$SYS/lib/pkgconfig" PKG_CONFIG_PATH=
unset CMAKE_PREFIX_PATH CPATH LIBRARY_PATH C_INCLUDE_PATH
# Build-time helpers (glib's tools) find the staged libraries through their @rpath names.
export DYLD_FALLBACK_LIBRARY_PATH="$SYS/lib:/usr/lib"

PREFIX_MAP="-ffile-prefix-map=$SRC/=src/ -ffile-prefix-map=$BUILD/=build/ -ffile-prefix-map=$SYS/=$PREFIX/"
export CFLAGS="-O2 -arch arm64 $PREFIX_MAP" OBJCFLAGS="-O2 -arch arm64 $PREFIX_MAP"
export CXXFLAGS="-O2 -arch arm64 $PREFIX_MAP" OBJCXXFLAGS="-O2 -arch arm64 $PREFIX_MAP"
export LDFLAGS="-arch arm64 -Wl,-headerpad_max_install_names"

# ── Sources ─────────────────────────────────────────────────────────────
# fetch <name>: the verified tarball in DL/<name>/, from the cache or the pinned URL.
fetch() {
  local name=$1 url want file dest p
  url=$(pin "$name" 3) want=$(pin "$name" 4) file=$(tarball "$name")
  dest=$DL/$name/$file
  mkdir -p "$DL/$name"
  if [ -f "$dest" ] && [ "$(sha256 "$dest")" = "$want" ]; then return 0; fi
  if [ -n "${ARM64_MEDIA_SOURCES:-}" ] && [ -f "$ARM64_MEDIA_SOURCES/$file" ]; then
    cp "$ARM64_MEDIA_SOURCES/$file" "$dest"
    [ "$(sha256 "$dest")" = "$want" ] || die "$file does not match its pin $want"
    return 0
  fi
  if [ -n "$CACHE" ]; then
    for p in "$CACHE/$file" "$CACHE/cache/$file" "$CACHE"/*/"$file"; do
      if [ -f "$p" ] && [ "$(sha256 "$p")" = "$want" ]; then cp -c "$p" "$dest"; return 0; fi
    done
  fi
  step "downloading $file"
  curl -fsSL --retry 3 -o "$dest.part" "$url"
  mv "$dest.part" "$dest"
  [ "$(sha256 "$dest")" = "$want" ] || die "$file does not match its pin $want"
}
# unpack <name>: a fresh SRC/<name> from its tarball; prints the directory.
unpack() {
  local name=$1 dir=$SRC/$1
  rm -rf "$dir" && mkdir -p "$dir" || return 1
  tar -xf "$DL/$name/$(tarball "$name")" -C "$dir" --strip-components 1 || return 1
  echo "$dir"
}
NAMES=$(echo "$PINS" | awk -F'|' 'NF { print $1 }')
for n in $NAMES; do fetch "$n"; done

MESON_DIR=$(unpack meson)
meson() { "$PYTHON" "$MESON_DIR/meson.py" "$@"; }
cat > "$WORK/native.ini" <<EOF
[binaries]
pkg-config = '$TOOLS/pkg-config'
EOF

stamp_of() {
  # Components build in dependency order. Each completed stamp includes its own inputs.
  local deps="" dep stamp
  case $1 in
    libvorbis) deps=libogg ;;
    glib) deps="libffi pcre2"; set -- "$@" "$(pin proxy-libintl 4)" ;;
    gstreamer) deps=glib ;;
    gst-plugins-base) deps="gstreamer orc libvorbis" ;;
    gst-plugins-*) deps=gst-plugins-base ;;
    gst-libav) deps="gst-plugins-base ffmpeg" ;;
  esac
  case $1 in glib|orc|gstreamer|gst-*) set -- "$@" "$(pin meson 4)" ;; esac
  for dep in $deps; do
    read -r stamp < "$BUILD/.$dep.done" || return 1
    set -- "$@" "$dep=$stamp"
  done
  printf '%s\n' "$(pin "$1" 4)" "$MACOSX_DEPLOYMENT_TARGET" "${@:2}" | shasum -a 256 | cut -d' ' -f1
}
built() {
  local saved expected
  [ -s "$BUILD/.$1.done" ] && read -r saved < "$BUILD/.$1.done" || return 1
  expected=$(stamp_of "$@") && [ "$saved" = "$expected" ]
}
mark() { stamp_of "$@" > "$BUILD/.$1.done"; }

# meson_build <name> <options...>: configure, build and stage one meson project.
meson_build() {
  local name=$1 src
  shift
  if built "$name" "$@"; then return 0; fi
  step "building $name"
  src=$(unpack "$name")
  if [ "$name" = glib ]; then
    # GLib's fallback for libintl, from its own wrap file (macOS has no libintl).
    mkdir -p "$src/subprojects/proxy-libintl-0.5"
    tar -xf "$DL/proxy-libintl/$(tarball proxy-libintl)" -C "$src/subprojects/proxy-libintl-0.5" \
      --strip-components 1
  fi
  rm -rf "${BUILD:?}/$name"
  meson setup "$BUILD/$name" "$src" --native-file "$WORK/native.ini" --prefix "$PREFIX" \
    --libdir lib --buildtype release --default-library shared --wrap-mode nodownload \
    -Db_lto=false "$@" > "$BUILD/$name.setup.log" 2>&1 \
    || { tail -30 "$BUILD/$name.setup.log"; die "$name: meson setup failed"; }
  nice -n 10 "$NINJA" -C "$BUILD/$name" -j "$JOBS" > "$BUILD/$name.build.log" 2>&1 \
    || { tail -30 "$BUILD/$name.build.log"; die "$name: build failed"; }
  meson install -C "$BUILD/$name" --no-rebuild --destdir "$STAGE" > "$BUILD/$name.install.log" 2>&1 \
    || { tail -30 "$BUILD/$name.install.log"; die "$name: install failed"; }
  mark "$name" "$@"
}

# autotools_build <name> <configure options...>
autotools_build() {
  local name=$1 src
  shift
  if built "$name" "$@"; then return 0; fi
  step "building $name"
  src=$(unpack "$name")
  # libvorbis 1.3.7 passes a flag today's ld rejects (Homebrew removes it the same way).
  [ "$name" != libvorbis ] || sed -i '' 's/ -force_cpusubtype_ALL//g' "$src/configure"
  rm -rf "${BUILD:?}/$name" && mkdir -p "$BUILD/$name"
  (cd "$BUILD/$name" && "$src/configure" --prefix="$PREFIX" "$@") > "$BUILD/$name.setup.log" 2>&1 \
    || { tail -30 "$BUILD/$name.setup.log"; die "$name: configure failed"; }
  nice -n 10 make -C "$BUILD/$name" -j "$JOBS" > "$BUILD/$name.build.log" 2>&1 \
    || { tail -30 "$BUILD/$name.build.log"; die "$name: build failed"; }
  make -C "$BUILD/$name" install DESTDIR="$STAGE" > "$BUILD/$name.install.log" 2>&1 \
    || { tail -30 "$BUILD/$name.install.log"; die "$name: install failed"; }
  mark "$name" "$@"
}

# libtool and FFmpeg name their libraries by absolute path; the staged copies get @rpath
# names like meson's, so everything links the same way.
rpath_ids() {
  local f id
  for f in "$SYS"/lib/*.dylib; do
    [ -L "$f" ] && continue
    id=$(otool -D "$f" | tail -n 1)
    case $id in "$PREFIX"/lib/*) install_name_tool -id "@rpath/${id##*/}" "$f" 2>/dev/null ;; esac
    while read -r dep; do
      case $dep in "$PREFIX"/lib/*) install_name_tool -change "$dep" "@rpath/${dep##*/}" "$f" 2>/dev/null ;; esac
    done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
    # Cached stages can already have @rpath names but a stale signature.
    codesign --verify --strict "$f" 2>/dev/null || codesign --force --sign - "$f"
  done
}

# ── Build ───────────────────────────────────────────────────────────────
autotools_build libffi --disable-static --disable-docs --disable-multi-os-directory
autotools_build pcre2 --disable-static --enable-pcre2-8 --disable-pcre2-16 --disable-pcre2-32 \
  --disable-jit --disable-pcre2grep-libz --disable-pcre2grep-libbz2 --disable-pcre2test-libedit
# Vorbis for vorbisdec (gst-libav leaves Vorbis to it) and Ogg for oggdemux. GStreamer's vorbis
# plugin always links libvorbisenc too (royalty-free, BSD); nothing in Wine asks for an encoder.
autotools_build libogg --disable-static
autotools_build libvorbis --disable-static --disable-docs --disable-examples --disable-oggtest
rpath_ids
meson_build glib -Dtests=false -Dinstalled_tests=false -Dintrospection=disabled -Dnls=disabled \
  -Dman-pages=disabled -Ddocumentation=false -Dsysprof=disabled -Dlibelf=disabled \
  -Dselinux=disabled -Dxattr=false -Dlibmount=disabled -Ddtrace=disabled -Dsystemtap=disabled
# Some GStreamer meson files look these up on PATH (gst/gl: glib-mkenums).
for t in "$SYS"/bin/glib-*; do ln -sf "$t" "$TOOLS/"; done
meson_build orc -Dorc-test=disabled -Dtests=disabled -Dbenchmarks=disabled -Dexamples=disabled \
  -Dhotdoc=disabled -Dtools=disabled

# FFmpeg: LGPL, decode only (no encoders, muxers, devices, network, programs, autodetected
# system libraries; zlib from macOS). swresample is there for the Opus decoder.
ffmpeg_config=(--prefix="$PREFIX" --install-name-dir=@rpath
  --enable-shared --disable-static --disable-programs --disable-doc --disable-debug
  --disable-network --disable-autodetect --disable-everything --disable-avdevice
  --disable-swscale --disable-postproc --enable-zlib
  --enable-decoder="$FFMPEG_DECODERS" --enable-parser="$FFMPEG_PARSERS"
  --enable-demuxer="$FFMPEG_DEMUXERS" --enable-bsf="$FFMPEG_BSFS"
  --enable-filter="$FFMPEG_FILTERS" --enable-protocol=file
  --cc=clang --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS")
if ! built ffmpeg "${ffmpeg_config[@]}"; then
  step "building ffmpeg"
  src=$(unpack ffmpeg)
  rm -rf "${BUILD:?}/ffmpeg" && mkdir -p "$BUILD/ffmpeg"
  (cd "$BUILD/ffmpeg" && "$src/configure" "${ffmpeg_config[@]}") > "$BUILD/ffmpeg.setup.log" 2>&1 \
    || { tail -30 "$BUILD/ffmpeg.setup.log"; die "ffmpeg: configure failed"; }
  grep -q '^#define FFMPEG_LICENSE "LGPL version 2.1 or later"' "$BUILD/ffmpeg/config.h" \
    || die "ffmpeg is not configured as LGPL-2.1-or-later"
  grep -qE '^#define CONFIG_(GPL|NONFREE|GPLV3) 1' "$BUILD/ffmpeg/config.h" && die "ffmpeg enables GPL or non-free code"
  grep -qE '^#define CONFIG_[A-Z0-9_]+_(ENCODER|MUXER) 1' "$BUILD/ffmpeg/config_components.h" \
    && die "ffmpeg enables an encoder or muxer"
  # configure drops a requested decoder whose dependencies are off, without an error.
  for d in ${FFMPEG_DECODERS//,/ }; do
    grep -q "^#define CONFIG_$(echo "$d" | tr '[:lower:]' '[:upper:]')_DECODER 1" "$BUILD/ffmpeg/config_components.h" \
      || die "ffmpeg left out the $d decoder"
  done
  # avcodec_configuration() returns the configure line; keep the build paths out of it.
  sed -i '' -e "/^#define FFMPEG_CONFIGURATION /s|$WORK/||g" "$BUILD/ffmpeg/config.h"
  nice -n 10 make -C "$BUILD/ffmpeg" -j "$JOBS" > "$BUILD/ffmpeg.build.log" 2>&1 \
    || { tail -30 "$BUILD/ffmpeg.build.log"; die "ffmpeg: build failed"; }
  make -C "$BUILD/ffmpeg" install DESTDIR="$STAGE" > "$BUILD/ffmpeg.install.log" 2>&1 \
    || { tail -30 "$BUILD/ffmpeg.install.log"; die "ffmpeg: install failed"; }
  rpath_ids
  mark ffmpeg "${ffmpeg_config[@]}"
fi

common_gst=(-Dnls=disabled -Ddoc=disabled -Dtests=disabled
  -Dpackage-origin=https://github.com/raymondchins/Bridgeplay)
# gst-inspect-1.0 (tools) is built for checks only; it is not shipped.
meson_build gstreamer "${common_gst[@]}" -Dexamples=disabled -Dbenchmarks=disabled \
  -Dintrospection=disabled -Dcheck=disabled -Dlibunwind=disabled -Dlibdw=disabled \
  -Dbash-completion=disabled -Dptp-helper=disabled -Dtools=enabled
meson_build gst-plugins-base "${common_gst[@]}" -Dauto_features=disabled -Dexamples=disabled \
  -Dintrospection=disabled -Dtools=disabled -Dorc=enabled -Daudioconvert=enabled \
  -Daudioresample=enabled -Dplayback=enabled -Dtypefind=enabled -Dvideoconvertscale=enabled \
  -Dogg=enabled -Dvorbis=enabled \
  -Dgl=enabled -Dgl_api=opengl -Dgl_platform=cgl -Dgl_winsys=cocoa
meson_build gst-plugins-good "${common_gst[@]}" -Dauto_features=disabled -Dexamples=disabled \
  -Dorc=enabled -Disomp4=enabled -Davi=enabled -Dmatroska=enabled -Daudioparsers=enabled \
  -Dwavparse=enabled -Did3demux=enabled -Ddeinterlace=enabled -Dvideofilter=enabled
meson_build gst-plugins-bad "${common_gst[@]}" -Dauto_features=disabled -Dexamples=disabled \
  -Dintrospection=disabled -Dtools=disabled -Dorc=enabled -Dgpl=disabled -Dgl=enabled -Dapplemedia=enabled \
  -Dvideoparsers=enabled -Dmpegdemux=enabled -Dmpegtsdemux=enabled
meson_build gst-plugins-ugly "${common_gst[@]}" -Dauto_features=disabled -Dgpl=disabled \
  -Dorc=disabled -Dasfdemux=enabled
meson_build gst-libav -Ddoc=disabled -Dtests=disabled \
  -Dpackage-origin=https://github.com/raymondchins/Bridgeplay
# meson installs some libraries under their absolute /opt names: all @rpath, so Wine's modules
# link @rpath/<name> and find it through the rpath in wine-configure.args.
rpath_ids

# ── root/: the run-time files ───────────────────────────────────────────
step "assembling root/"
ROOT=$OUT/root EXT=$OUT/root/lib/external
rm -rf "$ROOT" && mkdir -p "$EXT/gstreamer-1.0"
# Libraries named @rpath/X: plugins, then the libraries they and Wine need, transitively.
queue=()
for p in $PLUGINS; do
  f=$SYS/lib/gstreamer-1.0/libgst$p.dylib
  [ -f "$f" ] || die "plugin $p was not built"
  cp "$f" "$EXT/gstreamer-1.0/"
  queue+=("$f")
done
for pc in $GST_PKGS $FFMPEG_PKGS; do
  for l in $("$TOOLS/pkg-config" --libs-only-l "$pc"); do queue+=("$SYS/lib/lib${l#-l}.dylib"); done
done
while [ ${#queue[@]} -gt 0 ]; do
  f=${queue[0]} queue=("${queue[@]:1}")
  real=$(realpath "$f")
  while read -r dep; do
    case $dep in
      @rpath/*|"$PREFIX"/lib/*) name=${dep##*/} ;;
      /usr/lib/*|/System/*) continue ;;
      *) die "$(basename "$f") links $dep" ;;
    esac
    [ -e "$EXT/$name" ] && continue
    [ -f "$SYS/lib/$name" ] || die "$(basename "$f") links $name, which was not staged"
    cp "$(realpath "$SYS/lib/$name")" "$EXT/$name"
    queue+=("$SYS/lib/$name")
  done < <(otool -L "$real" | tail -n +2 | awk '{print $1}' | grep -vx "$(otool -D "$real" | tail -n 1)")
done
# Wine links these by their versioned names; make sure each one is there.
for pc in $GST_PKGS $FFMPEG_PKGS; do
  for l in $("$TOOLS/pkg-config" --libs-only-l "$pc"); do
    name=$(otool -D "$SYS/lib/lib${l#-l}.dylib" | tail -n 1)
    [ -f "$EXT/${name##*/}" ] || cp "$(realpath "$SYS/lib/${name##*/}")" "$EXT/${name##*/}"
  done
done
# Relative names (the plugins one level down), no rpaths, local symbols stripped.
for f in "$EXT"/*.dylib "$EXT"/gstreamer-1.0/*.dylib; do
  chmod u+w "$f"
  up=""
  case $f in "$EXT"/gstreamer-1.0/*) up=../ ;; esac
  install_name_tool -id "@loader_path/$(basename "$f")" "$f" 2>/dev/null
  while read -r dep; do
    case $dep in
      @rpath/*|"$PREFIX"/lib/*) install_name_tool -change "$dep" "@loader_path/$up${dep##*/}" "$f" 2>/dev/null ;;
    esac
  done < <(otool -L "$f" | tail -n +3 | awk '{print $1}')
  while read -r rp; do
    install_name_tool -delete_rpath "$rp" "$f" 2>/dev/null
  done < <(otool -l "$f" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }')
  strip -x "$f" 2>/dev/null
  # install_name_tool and strip leave a broken ad hoc signature; the engine build signs.
  codesign --remove-signature "$f" 2>/dev/null || true
done
# Every dependency resolves inside root/ or to the system.
bad=0
for f in "$EXT"/*.dylib "$EXT"/gstreamer-1.0/*.dylib; do
  while read -r dep; do
    case $dep in
      /usr/lib/*|/System/*) ;;
      @loader_path/*) [ -f "$(dirname "$f")/${dep#@loader_path/}" ] || { echo "  ${f#"$ROOT"/} links missing $dep"; bad=1; } ;;
      *) echo "  ${f#"$ROOT"/} links $dep"; bad=1 ;;
    esac
  done < <(otool -L "$f" | tail -n +3 | awk '{print $1}')
  load_commands=$(otool -l "$f")
  case $load_commands in
    *'cmd LC_RPATH'*) echo "  ${f#"$ROOT"/} has an rpath"; bad=1 ;;
  esac
done
[ "$bad" = 0 ] || die "root/ is not self-contained"

# Licences, as each release tarball ships them.
L=$ROOT/share/licenses
licence() {
  local part=$1 src=$SRC/$1 f
  shift
  mkdir -p "$L/$part"
  for f in "$@"; do cp "$src/$f" "$L/$part/"; done
}
licence libffi LICENSE
licence pcre2 LICENCE.md
licence glib COPYING LICENSES/LGPL-2.1-or-later.txt
mkdir -p "$L/proxy-libintl"
cp "$SRC/glib/subprojects/proxy-libintl-0.5/COPYING" "$L/proxy-libintl/"
licence orc COPYING
licence libogg COPYING
licence libvorbis COPYING
licence ffmpeg COPYING.LGPLv2.1 LICENSE.md
licence gstreamer COPYING
for m in gst-plugins-base gst-plugins-good gst-plugins-bad gst-plugins-ugly gst-libav; do licence "$m" COPYING; done

leaks=$(grep -rlF -e "$HOME/" -e "$OUT/" "$ROOT" || true)
[ -z "$leaks" ] || { printf '  %s\n' "$leaks"; die "these files carry this machine's paths"; }

# ── source/, SOURCES.txt, wine-configure.args ───────────────────────────
rm -rf "$OUT/source" && mkdir -p "$OUT/source"
lines=""
for n in $NAMES; do
  [ "$n" = meson ] && continue
  cp -c "$DL/$n/$(tarball "$n")" "$OUT/source/"
  lines="$lines  media/$(tarball "$n")  $n $(pin "$n" 2), $(pin "$n" 5): $(pin "$n" 3), sha256 $(pin "$n" 4)
"
done
cat > "$OUT/SOURCES.txt" <<EOF
Media stack in lib/external (GStreamer $GST, FFmpeg $(pin ffmpeg 2), GLib $(pin glib 2)), unmodified
release tarballs built by build-arm64-media.sh (prefix $PREFIX), FFmpeg LGPL decode-only:
$lines  Build tool: meson $(pin meson 2), $(pin meson 3), sha256 $(pin meson 4)
EOF

# Without the staged lib dir as an rpath (gstreamer-1.0.pc adds one): nothing may point here.
# winegstreamer.so and winedmo.so sit in lib/wine/aarch64-unix: they find lib/external through
# this rpath, and the header padding lets the engine build rewrite their load commands.
WINE_LINK="-Wl,-rpath,@loader_path/../../external -Wl,-headerpad_max_install_names"
pcflags() { "$TOOLS/pkg-config" "$@" | tr ' ' '\n' | grep -v -e '^$' -e '^-Wl,-rpath,' | paste -sd ' ' -; }
{
  echo --with-gstreamer
  echo "GSTREAMER_CFLAGS=$(pcflags --cflags "$GST_PKGS") -ffile-prefix-map=$OUT/=media/"
  echo "GSTREAMER_LIBS=$(pcflags --libs "$GST_PKGS") $WINE_LINK"
  echo --with-ffmpeg
  echo "FFMPEG_CFLAGS=$(pcflags --cflags "$FFMPEG_PKGS") -ffile-prefix-map=$OUT/=media/"
  echo "FFMPEG_LIBS=$(pcflags --libs "$FFMPEG_PKGS") $WINE_LINK"
} > "$OUT/wine-configure.args"

step "done: $(du -sh "$ROOT" | cut -f1) in root/ ($(find "$EXT" -name '*.dylib' | wc -l | tr -d ' ') dylibs), $(du -sh "$OUT/source" | cut -f1) of source"
