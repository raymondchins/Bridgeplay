# winebus-patch

`winecx-sdl-mappings.patch` fixes `sdl_bus_load_mappings()` in `dlls/winebus.sys/main.c` (the
PE half). It wrote each mapping to `mappings[count]` after `count++` and terminated
`mappings[len]`, so any value under winebus's `map` key wrote past the array and crashed
winebus with every pad on it. Against winecx `e0aa380`; the build and pin are in
`docs/WINECX.md` (Controllers).

WineCX 11.23 (winecx `aa8cf4a`, runtime 4.9.0) uses the same patch unchanged; the build is in
`docs/WINECX.md` (Building the 11.23 files).

## WineCX 11.17 HID reports

Sean Reid’s Wine commit `43761b4f33283d6803de4f67523633e2e1689ea7` (LGPL-2.1-or-later)
limits each input report to the length in the device descriptor before winebus queues
or caches it. Apply it after the SDL mapping fix for 11.17 only.

Run from the Bridgeplay root with a WineCX clone at `scratch/winecx-ngx` and a fresh
build directory. The test runs the patched function with a mock device. Use the
11.17 default PE flags for both the driver and its runtime libraries.

```sh
set -e
repo=$PWD
work=$repo/scratch/runtime-hid/rebuild
mkdir -p "$work/winecx" "$work/build"
git -C scratch/winecx-ngx archive e0aa380780b73e20fabcfe78fd42713b94929a53 | tar -xf - -C "$work/winecx"
patch -d "$work/winecx" -p1 < winebus-patch/winecx-sdl-mappings.patch
patch -d "$work/winecx" -p1 < winebus-patch/winecx-11.17-hid-report-length.patch
cd "$work/build"
sed -n '/^static void process_hid_report(/,/^}/p' ../winecx/dlls/winebus.sys/main.c > process_hid_report.inc
clang -I. "$repo/winebus-patch/test-hid.c" -o test-hid
./test-hid
export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer MACOSX_DEPLOYMENT_TARGET=26.0
export PATH="/opt/homebrew/opt/bison/bin:$PATH"
ac_cv_func_pipe2=no ../winecx/configure --host=x86_64-apple-darwin24 --enable-archs=i386,x86_64 \
  --disable-tests --without-x --without-wayland --without-oss --without-alsa --without-pulse \
  --without-sane --without-usb --without-v4l2 --without-pcap --without-capi --without-opencl \
  --without-cups --without-freetype --without-gstreamer --without-ffmpeg \
  CC="/usr/bin/clang -arch x86_64" CXX="/usr/bin/clang++ -arch x86_64" \
  CFLAGS="-O3 -Wno-error=implicit-function-declaration" CROSSCFLAGS="-g -O2"
make -j8 dlls/winebus.sys/x86_64-windows/winebus.sys
x86_64-w64-mingw32-strip --strip-debug -o "$work/winebus-winecx-11.17.sys" \
  dlls/winebus.sys/x86_64-windows/winebus.sys
shasum -a 256 "$work/winebus-winecx-11.17.sys"
```

Copy the stripped file to `app/Sources/BridgeplayApp/Resources/` and update the 11.17 pin.
