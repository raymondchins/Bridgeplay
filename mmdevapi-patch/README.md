# mmdevapi-patch

`winecx-follow-system-default.patch` makes Wine's mmdevapi notice when macOS changes its
default output or input while a game runs, and send `OnDefaultDeviceChanged` to the game's
notification clients, as Windows does. Without it a game stays on the speakers after
headphones are connected (Deadlock, #3862). Against winecx `e0aa380`; the design, the build
and the pins are in `docs/WINECX.md` (Default audio device).

WineCX 11.23 (winecx `aa8cf4a`, runtime 4.9.0) uses
`winecx-11.23-follow-system-default.patch` over winecx-gptk's `0006`. It retains
the last endpoint snapshot on an incomplete CoreAudio scan and updates the default
and active endpoint states together. Build and ship both architectures of WinMM with
`winecx-11.23-winmm-default-mapping.patch` as well. WinMM registers after its maps are
built and handles default changes only for endpoints in those maps. See
`docs/WINECX.md` (Building the 11.23 files) for both recipes and pins.
