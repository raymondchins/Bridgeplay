# winecoreaudio render buffer patch (WineCX 11.17)

`winecoreaudio.drv` set the CoreAudio device buffer to Wine's whole 10 ms period. A render
callback then regularly asked for more frames than the client had written, and
`ca_render_cb` padded the shortfall with silence, heard as crackling (Deadlock, CS2;
CodeWeavers' Deadlock tip works around it with a 96 kHz output). `winecx-render-buffer.patch`
(against winecx `e0aa380`) asks for half a period on output streams; Wine's period stays
10 ms. Capture streams are unchanged.

Verified 2026-10-12: Deadlock at 44.1 kHz no longer crackles.

For 11.17, apply `winecx-render-buffer.patch` then `winecx-11.23-event-timer.patch`
to winecx `e0aa380`. Use Xcode 27.0 (27A266a) and configure a private build as in
`winemac-patch/README.md` with `--enable-archs=i386,x86_64`. Set `runtime` to the
4.7.3 runtime's `lib/wine/x86_64-unix` directory. From the build directory, run

    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    export SDKROOT="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk"
    export MACOSX_DEPLOYMENT_TARGET=26.0
    cp "$runtime/ntdll.so" dlls/ntdll/ntdll.so
    so=dlls/winecoreaudio.drv/winecoreaudio.so
    make -o dlls/ntdll/ntdll.so "$so"
    codesign -fs - -i winecoreaudio-5555494448b257546f33317180481a4e0075393b "$so"
    codesign --verify --strict "$so"

The deployment target keeps the driver loadable on macOS 26. `make mincheck` checks it.
Pins: `FreeEngineWinecx.v1117.audio`, `docs/WINECX.md`, and its line in `SignedPin.swift` (the new sha256 and its hash without the signature, see `docs/WINECX.md`, Shipped binaries).

WineCX 11.23 (winecx `aa8cf4a`, runtime 4.9.0) uses `winecx-11.23-render-buffer.patch`
over winecx-gptk's `0005`. It requests half a Wine period at stream creation and
on migration, bounded by the destination's supported range. Incomplete endpoint
scans return `S_FALSE` so mmdevapi can retain its cached endpoints. The build and
pins are in `docs/WINECX.md` (Building the 11.23 files).

WineCX 11.17 uses `winecx-11.23-event-timer.patch` after its buffer patch. A polling client
has no event to signal, so it can render without a timer thread. An event client
gets its timer on the first successful start and reuses it after a stop.
Run `python3 winecoreaudio-patch/check-event-timer.py winecx/dlls/winecoreaudio.drv/coreaudio.c`
against the patched source to check both paths and failed starts.
