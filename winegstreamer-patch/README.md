# winegstreamer-patch

`winecx-11.17-offer-nv12.patch` lets WineCX 11.17's H.264 decoder MFT list NV12 on macOS.
winecx `e0aa380` carries a CodeWeavers hack ("CW HACK 26265") in
`dlls/winegstreamer/video_decoder.c`, `transform_GetOutputAvailableType`: when the host is
Darwin it skips NV12, logs `Skipping NV12 output format` and lists YV12 twice instead. The hack
gives no reason. `SetOutputType` still takes NV12, and the decode and copy paths have no macOS
code, so the skip only hid the type. Unreal Engine 5's Electra player takes only NV12 from the
decoder, so its videos played black with sound. The patch removes the hack and its
`is_macos()` helper, so the function matches upstream Wine. The Wine code keeps its
[LGPL-2.1-or-later license](../LICENSE.wine).

This fixes system-memory output, the default. With a D3D11 device manager
(`MFT_MESSAGE_SET_D3D_MANAGER`) the decoder's samples are D3D11 textures, and NV12 still fails
there, with or without the patch: D3DMetal creates NV12 textures for the GPU but refuses the
NV12 staging texture mfplat's DXGI buffer copies through (`dlls/mfplat/buffer.c`,
`dxgi_surface_buffer_create_readback_texture`; D3DMetal logs `Unsupported: Planar texture
(mips/MSAA/RT/DS/UAV/CPU access)`), so `ProcessOutput` returns `MF_E_UNEXPECTED`. The old
fallback was no better there: YV12 has no DXGI format, so mfplat asks for a
`DXGI_FORMAT_UNKNOWN` texture. Making the D3D11 path work needs an mfplat upload that avoids
an NV12 staging texture; this patch doesn't do that.

Run from the Bridgeplay root with a winecx checkout at `scratch/winecx-ngx`, Homebrew Bison
and MinGW-w64 GCC 16.2.0 for both targets. Only the PE halves are built, so configure needs
`--enable-winegstreamer` in place of GStreamer's development files.

```sh
set -e
mkdir -p scratch/runtime-gst/{winecx,build}
git -C scratch/winecx-ngx archive e0aa380780b73e20fabcfe78fd42713b94929a53 |
    tar -xf - -C scratch/runtime-gst/winecx
patch -d scratch/runtime-gst/winecx -p1 -F0 < winegstreamer-patch/winecx-11.17-offer-nv12.patch
cd scratch/runtime-gst/build
export PATH="/opt/homebrew/opt/bison/bin:$PATH"
../winecx/configure --host=x86_64-apple-darwin24 --enable-archs=i386,x86_64 --disable-tests \
    --without-x --without-wayland --without-oss --without-alsa --without-pulse --without-sane \
    --without-usb --without-v4l2 --without-pcap --without-capi --without-opencl --without-cups \
    --without-freetype --without-gstreamer --without-ffmpeg --enable-winegstreamer \
    CC="/usr/bin/clang -arch x86_64" CXX="/usr/bin/clang++ -arch x86_64" \
    CFLAGS="-O2 -Wno-error=implicit-function-declaration" CROSSCFLAGS=-O2
make -j8 dlls/winegstreamer/{x86_64,i386}-windows/winegstreamer.dll
x86_64-w64-mingw32-strip --strip-debug -o ../winegstreamer-winecx-11.17.dll dlls/winegstreamer/x86_64-windows/winegstreamer.dll
i686-w64-mingw32-strip --strip-debug -o ../winegstreamer-winecx-11.17-i386.dll dlls/winegstreamer/i386-windows/winegstreamer.dll
```

Without the patch, both stripped DLLs match runtime 4.7.3 byte for byte except the PE
timestamp and checksum. `strip` writes the current time there, so a rebuild matches the pinned
DLLs the same way. The patched DLLs keep the runtime's imported DLLs and its eight exports;
they no longer import ntdll's `wine_get_host_version`.

`test.sh` checks a build under a WineCX runner without a game. It copies the runner (an APFS
clone) and a fresh prefix into a temporary folder, with no display driver so nothing opens a
window, and removes both afterwards. `test-h264-nv12.c` creates the H.264 decoder, lists its
output types and decodes one solid 640x360 or 202x114 frame from ffmpeg to NV12. It checks every
Y sample and interleaved U/V pair of the picture (the decoder pads to whole macroblocks), in
system memory and, with a D3D11 device manager, in the decoder's own D3D11 textures. The D3D11 run is printed but not counted, because it fails
on D3DMetal either way (above). It needs ffmpeg and MinGW-w64; a full run takes about five
minutes, most of it GStreamer's first plugin scan.

```sh
runner="$HOME/Library/Application Support/bridgeplay/runners/crossover-winecx-11.17/CrossOver"
# Baseline: the recipe above without the patch line, stripped into scratch/runtime-gst/stock/.
winegstreamer-patch/test.sh "$runner" scratch/runtime-gst/stock/winegstreamer-winecx-11.17.dll \
    scratch/runtime-gst/stock/winegstreamer-winecx-11.17-i386.dll    # NV12 not offered, 3 of 3 fail
winegstreamer-patch/test.sh "$runner" scratch/runtime-gst/winegstreamer-winecx-11.17.dll \
    scratch/runtime-gst/winegstreamer-winecx-11.17-i386.dll
```

An engine set up by Bridgeplay already has the patched DLLs, so `test.sh "$runner"` without DLL
arguments tests the patch, not the runtime's decoder.

`FORCE=1` also sets NV12 on a decoder that does not list it and decodes anyway.
