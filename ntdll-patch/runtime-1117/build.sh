#!/bin/bash
# From the repo root: bash ntdll-patch/runtime-1117/build.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
mkdir -p scratch/runtime-msync
out=$(mktemp -d "$root/scratch/runtime-msync/run.XXXXXX")
echo "$out"
mkdir "$out/winecx" "$out/build"
git -C scratch/winecx-ngx archive e0aa380780b73e20fabcfe78fd42713b94929a53 | tar -xf - -C "$out/winecx"
cd "$out/build"
export PATH="/opt/homebrew/opt/bison/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=26.0
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export SDKROOT="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk"
ac_cv_func_pipe2=no ../winecx/configure --prefix=/opt/whiskywine \
    --host=x86_64-apple-darwin24 --enable-archs=i386,x86_64 \
    --disable-tests --without-x --without-wayland --without-oss --without-alsa --without-pulse \
    --without-sane --without-usb --without-v4l2 --without-pcap --without-capi --without-opencl \
    --without-cups --without-freetype --without-gstreamer --without-ffmpeg \
    CC="/usr/bin/clang -arch x86_64" CXX="/usr/bin/clang++ -arch x86_64" \
    CFLAGS="-O2 -Wno-error=implicit-function-declaration" > ../configure.log

build() {
    make -j8 dlls/ntdll/ntdll.so > "../$1.log"
    mv dlls/ntdll/ntdll.so "../$1.so"
    install_name_tool -add_rpath @loader_path/../../ "../$1.so"
    codesign -fs - -i ntdll-55554944464318a8e76e3d108d363a893dac6248 "../$1.so"
}
build baseline
# Force a rebuild even when make sees both source timestamps in the same second.
mv dlls/ntdll/unix/msync.o ../baseline-msync.o
patch -F 0 -d ../winecx -p1 < "$root"/winecx-gptk-patches/0007-ntdll-exit-when-wineserver-is-gone-during-msync-waits.patch
build ntdll-winecx-11.17
strings ../ntdll-winecx-11.17.so | grep -Fx 'wineserver is gone, exiting'
shasum -a 256 ../*.so
