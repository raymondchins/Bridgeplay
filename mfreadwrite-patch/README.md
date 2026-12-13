# WineCX 11.17 shared video output

Unity can ask the last video transform for a texture it can open on another
D3D11 device. Copying the frame into the reader's allocator loses that handle.
Adam Franke's [0008](../winecx-gptk-patches/0008-mfreadwrite-deliver-the-transform-sample-when-its-output-is-shared.patch)
returns the transform's sample when either sharing flag is set. This backport
changes only the patch context around WineCX 11.17's stream lookup. The Wine
code retains its [LGPL-2.1-or-later license](../LICENSE.wine).

Run from the Bridgeplay root with a fresh scratch directory, a winecx checkout
at `scratch/winecx-ngx`, Homebrew Bison and MinGW-w64 GCC 16.2.0 for both targets.

```sh
set -e
mkdir -p scratch/runtime-mf/{winecx,build}
git -C scratch/winecx-ngx archive e0aa380780b73e20fabcfe78fd42713b94929a53 |
    tar -xf - -C scratch/runtime-mf/winecx
patch -d scratch/runtime-mf/winecx -p1 -F0 < mfreadwrite-patch/winecx-11.17-shared-output.patch
sh mfreadwrite-patch/check.sh scratch/runtime-mf/winecx/dlls/mfreadwrite/reader.c
cd scratch/runtime-mf/build
export PATH="/opt/homebrew/opt/bison/bin:$PATH"
../winecx/configure --host=x86_64-apple-darwin24 --enable-archs=i386,x86_64 --disable-tests \
    --without-x --without-wayland --without-oss --without-alsa --without-pulse --without-sane \
    --without-usb --without-v4l2 --without-pcap --without-capi --without-opencl --without-cups \
    --without-freetype --without-gstreamer --without-ffmpeg \
    CC="/usr/bin/clang -arch x86_64" CXX="/usr/bin/clang++ -arch x86_64" \
    CFLAGS="-O2 -Wno-error=implicit-function-declaration" CROSSCFLAGS=-O2
make -j8 dlls/mfreadwrite/{x86_64,i386}-windows/mfreadwrite.dll
x86_64-w64-mingw32-strip --strip-debug -o ../mfreadwrite-winecx-11.17.dll dlls/mfreadwrite/x86_64-windows/mfreadwrite.dll
i686-w64-mingw32-strip --strip-debug -o ../mfreadwrite-winecx-11.17-i386.dll dlls/mfreadwrite/i386-windows/mfreadwrite.dll
```

For the baseline, omit the patch and its test. Both stripped DLLs matched
runtime 4.7.3 byte for byte except for the PE timestamp and checksum. The
patched DLLs retain the runtime's import table and all nine export ordinals
and names. The host test runs the reader code with mock attributes and an
allocator. It does not exercise D3D11 playback.
