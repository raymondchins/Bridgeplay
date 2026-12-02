# mmdevapi-patch

`winecx-follow-system-default.patch` makes Wine's mmdevapi notice when macOS changes its
default output or input while a game runs, and send `OnDefaultDeviceChanged` to the game's
notification clients, as Windows does. Without it a game stays on the speakers after
headphones are connected (Deadlock, #3862). Against winecx `e0aa380`; the design, the build
and the pins are in `docs/WINECX.md` (Default audio device).

WineCX 11.23 (winecx `aa8cf4a`, runtime 4.9.0) uses `winecx-11.23-follow-system-default.patch`, the same change re-applied to Wine 11.23 (its
`MMDevCol_Create` already checks `!This->devices`, so that hunk only adds the unlock and
free), over winecx-gptk's `0006` (`winecx-gptk-patches/`); the build is in
`docs/WINECX.md` (Building the 11.23 files).
