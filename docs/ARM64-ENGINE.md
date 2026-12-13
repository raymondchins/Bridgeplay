# Bridgeplay ARM64 engine

An opt-in engine that runs Windows games without Rosetta 2: native arm64 Wine, with FEX's
ARM64EC JIT translating x86-64 code (and its WOW64 build translating i386 code), and DXMT for
Direct3D 10 and 11. Steam shows it as "Bridgeplay ARM64 (FEX)" (compat tool
`bridgeplay-proton-silicon`, engine build `arm64fex-12.0`). It runs next to the WineCX engine;
games stay on WineCX unless picked per game or ARM64 is made the default.

On Apple Silicon with macOS 27 or later, open **Status → Other Engines** and set up
**ARM64 engine**. Bridgeplay downloads the [signed engine](https://github.com/raymondchins/Bridgeplay/releases/tag/arm64-engine-12.0-r1)
and verifies its SHA-256. To try it for one game, right-click the game in **Games** and
choose **Run With**. Keep WineCX installed for games that need it.

For offline setup, point `BRIDGEPLAY_ARM64_ENGINE_ARCHIVE` at the same archive.
After rebuilding, verify the loader signature and update the app pins from the new
manifest before testing.

## What's in it

| Part | Source | Licence |
|---|---|---|
| Wine 12.0-rc1, arm64 (aarch64 + ARM64EC + i386 PE, macOS arm64 unix side) | athei/wine `af7a71d3524c7187ea1896216c6a1602ef9c52bd` + [ntdll-patch/arm64/](../ntdll-patch/arm64/README.md) (steamclient redirect in `ntdll`) + every `*-patch/arm64/NNNN-*.patch` (Bridgeplay's Wine fixes, see Patches below) | LGPL-2.1-or-later |
| FEX: `libarm64ecfex.dll` (as `xtajit64.dll`), `libwow64fex.dll` (as `xtajit.dll`), their unix halves | athei/FEX `7cfbcc683c86a9f239e076437afb44e89a1e3903` | MIT |
| DXMT v0.81 ARM64X and i386 DLLs, arm64 `winemetal.so` | `dxmt-v0.81.tar.gz`, commit `ca4f7fb1865e8b5bf4e09026ed1763898b2e6709`, sha256 `476e59eccd974c3dc74510ea8a9d8d923684414ff1a67c3c76d919cc05eccbe3` | LGPL-2.1-or-later |
| GnuTLS 3.8.14 (with its included libunistring), libtasn1 4.21.0, Nettle 4.0, GMP 6.3.0 in `lib/external`, for schannel | release tarballs, sha256 pinned in the build script, built unmodified | GnuTLS and libtasn1 LGPL-2.1-or-later; Nettle and GMP LGPL-3.0-or-later or GPL-2.0-or-later |
| SDL 2.32.10 as `lib/libSDL2-2.0.0.dylib`, for winebus | `SDL2-2.32.10.tar.gz` + `winemac-patch/sdl2-*.patch` (the WineCX engine's three IOKit patches) | zlib |
| wine-mono 11.3.0 in `share/wine/mono` (arm64, x86 and x86-64 runtimes) | `wine-mono-11.3.0-arm64.tar.xz` from dl.winehq.org, unmodified | MIT, LGPL, GPL with exception, MS-PL, zlib (its `COPYING`) |
| Wine Gecko 2.47.4 x86 and x86-64 in `share/wine/gecko` | `wine-gecko-2.47.4-{x86,x86_64}.tar.xz` from dl.winehq.org, unmodified | MPL-2.0 and others (its `license.html`) |
| Media stack in `lib/external` (when `scripts/build-arm64-media.sh` exists) | that script's pins | its `SOURCES.txt` lines |
| FreeType, libpng, Brotli in `lib/external` | Homebrew bottles (versions in `share/licenses/SOURCES.txt`) | FTL, libpng, MIT |
| Build recipe | athei/mach9 `fc3481a1bebc3f68809d9accfad5c4f3da9bc5af` (configure flags, FEX CMake options) | zlib |
| PE toolchain | llvm-mingw 20261117 UCRT macOS universal, sha256 `98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa` | Apache-2.0 with LLVM exception |

Left out: Vulkan (no DXVK; Direct3D 10/11 go through DXMT, Direct3D 9 and older through wined3d
on Apple's OpenGL 4.1, which `winemac.so` still links despite `--without-opengl`; there is no
Direct3D 12 or D3DMetal), CUPS, Kerberos, and GStreamer and FFmpeg when the media script is
absent.

With GnuTLS, SDL2, wine-mono and Gecko in the engine, HTTPS from
Windows programs (WinHTTP, WinINet, schannel), controllers through SDL, .NET Framework programs
and MSHTML work as on the WineCX engine. Certificates are checked by Wine's `crypt32` against the
macOS trust settings (system, admin and user domains), not by GnuTLS. The run script and
`PrefixTools.addonOverrides` only turn `mscoree` and `mshtml` off for an ARM64 engine without
`share/wine/mono` or `share/wine/gecko`, so older builds keep working.

## Layout

The archive `bridgeplay-arm64-engine-12.0.tar.xz` holds `Bridgeplay ARM64.app`, laid out like
a CrossOver bundle so the run script's FEX flavour (`.fex`) uses it as is:

```
Contents/SharedSupport/CrossOver/
  .notproton-msync                    the run script turns WINEMSYNC on for this engine
  bin/wine -> ../lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine
  bin/wineserver-arm64, bin/wineserver -> wineserver-arm64
  lib/wine/aarch64-unix/              unix halves, the signed loader wine.app, winemetal.so, FEX .so files
  lib/wine/aarch64-windows/           Wine's ARM64X PE files, xtajit64.dll, xtajit.dll, winemetal.dll
  lib/wine/i386-windows/              Wine's i386 PE files (WOW64), winemetal.dll
  lib/notproton-backends/dxmt/{aarch64,i386}-windows/   DXMT's D3D DLLs, builtin marker stripped
  lib/external/                       FreeType, GnuTLS, libtasn1, Nettle, GMP and their libraries (and the media stack)
  lib/libSDL2-2.0.0.dylib             where winebus.so loads it and the run script looks for it
  share/wine/mono/wine-mono-11.3.0/, share/wine/gecko/wine-gecko-2.47.4-{x86,x86_64}/
  share/wine/, share/licenses/
```

Wine loads FreeType, GnuTLS and SDL2 by path: the build rewrites their `SONAME_*` in
`config.h` to `@loader_path/../../external/...` (`@loader_path/../../libSDL2-2.0.0.dylib`),
which dyld resolves against the module calling `dlopen` in `lib/wine/aarch64-unix`. Modules
that link a library directly (`winegstreamer.so`, `winedmo.so`) are pointed at
`lib/external` with `install_name_tool` after the install.

DXMT follows the other free engines ([DXMT.md](DXMT.md)): the winemetal pair in `lib/wine`,
the D3D DLLs (`d3d10core`, `d3d11`, `dxgi`, plus `nvapi64` and `nvngx` for arm64) in
`lib/notproton-backends/dxmt` with the 16 bytes at 0x40 overwritten by the same DOS stub as
`FreeEngine.stripBuiltinMarker`. There is no `lib/wine/x86_64-windows`: the app adds the
64-bit `lsteamclient.dll` there itself.

`engine-manifest.json`, written next to the archive, has the archive's sha256 and size, the
installed size, the source pins, the sha256 of every file and symlink target (keyed from
`Contents/`), and `app_pins`: the archive, the loader's executable, its team, and
`libarm64ecfex.dll`, `xtajit64.dll` and `aarch64-unix/winemetal.so`, keyed from the CrossOver
root as `FreeEngineArm64` pins them.

## Build

From the extracted source archive, run `scripts/build-arm64-engine.sh --from-source --unsigned`.
Each run prints its fresh work directory. Edit `wine/` or `fex/` before running it. Patches
apply to a copy. The build reads the packaged library, media and add-on source tarballs.
It still uses Homebrew, Meson and pinned binaries for DXMT, Mono, Gecko and llvm-mingw. Cache those
downloads in `ARM64_ENGINE_CACHE` or allow network access. Editing `dxmt/` alone does not
recompile the DXMT release binaries.

On an Apple Silicon Mac with Xcode 27, install `bison`, `cmake`, `ninja`, `freetype`, `xz`
and `pkgconf` (provides `pkg-config`) with Homebrew. For media builds, use only letters,
digits, `/`, `_`, `.` and `-` in the full path to `ARM64_ENGINE_WORK` or the standalone
media output directory.

```sh
BRIDGEPLAY_LOADER_PROFILE=/path/to/Bridgeplay_Wine_loader_DevID.provisionprofile \
  scripts/build-arm64-engine.sh --notarize
```

It fetches the pinned sources (or copies matching clones and downloads from
`ARM64_ENGINE_CACHE`), uses unmodified FEX and applies the Wine patches below,
builds GMP, libtasn1, Nettle, GnuTLS and SDL2 from their release tarballs (SDL2 with
`winemac-patch/sdl2-*.patch`), runs `scripts/build-arm64-media.sh` if it exists, builds Wine
(`make install-lib`, so no headers or tools) with `--with-gnutls --with-sdl`, the three FEX
trees, unpacks wine-mono and Gecko into `share/wine`, and assembles the bundle in
`ARM64_ENGINE_WORK` (default `~/bridgeplay-arm64-engine`). Import
libraries are removed and the PE files are built without debug info. Wine, FEX and the
libraries are configured with install prefixes under `/opt/bridgeplay-arm64` (only used
relative to the binaries' own location at run time; the libraries are staged with `DESTDIR`)
and `-ffile-prefix-map` for the source and build trees, so no shipped file carries the build
machine's paths (a build from another checkout path is not yet compared byte for byte). It stops if any file
still holds `$HOME/`, if any Mach-O file links anything but `/usr/lib`, `/System`, Wine's own
modules (`@rpath`) and files in the bundle (`@loader_path`), if a library Wine loads by path is
missing, or if `winebus.so` was built without SDL. Then it signs,
optionally notarizes, and writes the archive and manifest to `ARM64_ENGINE_OUT` (default
`$ARM64_ENGINE_WORK/out`). `--unsigned`
skips signing, but an ad hoc loader cannot start (it needs the entitlement for 4 KiB pages).
`ARM64_ENGINE_LOCK` names a lock directory (taken with `mkdir`) that the build holds while it
compiles and compresses, so timing runs on the same Mac are not skewed.

### Wine patches

`ntdll-patch/arm64/steamclient.patch` goes first. Then every `<name>-patch/arm64/NNNN-*.patch`
(four digits) is applied with `git apply` in file-name order across the folders, ties broken
by folder name, so the numbers set the order. A patch that does not apply stops the build, and
so does any other `*.patch` name in an `arm64/` folder, so none is skipped. A patch to
`configure.ac` must carry the regenerated `configure`, and one to `server/protocol.def` the
generated files, as Wine's own commits do; a patch to `configure` makes the next build
reconfigure. Each applied patch's sha256 is in the manifest under `pins.wine.patches`; the
source archive lists their paths in application order in `wine-patches.txt`.

### Media stack

`scripts/build-arm64-media.sh <dir>` runs before Wine's configure when it exists
(`ARM64_ENGINE_MEDIA=0` skips it, `=1` requires it). It leaves in `<dir>`:
`wine-configure.args` (Wine configure arguments, one per line; `--with-gstreamer` or
`--with-ffmpeg` drops the build's `--without-` default), `root/` (copied into the CrossOver
root; every Mach-O file in it links only the system and the bundle by `@loader_path`),
`source/` (packed into the source archive as `media/`) and `SOURCES.txt` (lines added to both
`SOURCES.txt` files).

## Sign and notarize

`scripts/sign-arm64-loader.sh <bundle> [--notarize]` (the build calls it):

- Signs every Mach-O file with `BRIDGEPLAY_SIGN_IDENTITY` (default the maintainer's Developer
  ID, team `AF38EA29BA`), hardened runtime and a secure timestamp.
- Signs `lib/wine/aarch64-unix/wine.app` with the profile from `BRIDGEPLAY_LOADER_PROFILE`
  embedded (App ID `dev.bridgeplay.wineloader`) and these entitlements:
  `com.apple.developer.cross-architecture-support` (granted by the profile: hardware TSO and
  4 KiB pages), `cs.allow-jit`, `cs.disable-executable-page-protection`,
  `cs.disable-library-validation`, `custom-x18-abi-toggle`, `device.audio-input`, and
  `cs.allow-dyld-environment-variables`, because the run script's launcher starts the loader
  with `DYLD_INSERT_LIBRARIES` (Steam's overlay, Bridgeplay's overlay shim). Before signing
  it sets `LSApplicationCategoryType` to `public.app-category.games` in the loader's
  `Info.plist`, since every game's process is this loader, so macOS can turn Game Mode on.
- With `--notarize`, zips the CrossOver folder, submits it with `notarytool` (keychain profile
  `BRIDGEPLAY_NOTARY_PROFILE`, default `bridgeplay-notary`, as in [RELEASING.md](RELEASING.md)),
  staples the ticket to `wine.app` and requires `spctl` to report `Notarized Developer ID`.

A Developer ID signature carries a secure timestamp, so every signed Mach-O file (the loader,
`winemetal.so`, the other `.so` files) hashes differently after each signing run, even from the
same source. Pin those from the manifest of the archive that ships.

Nothing may re-sign `wine.app` afterwards, not even ad hoc: that drops the entitlement. Other
`.so` files may be re-signed ad hoc after a patch, since library validation is off.

## Licences and source

Licence texts ship in `share/licenses/` and are listed in [NOTICE](../NOTICE).
`share/licenses/SOURCES.txt` names the exact source commits.

Patches applied (in name order, with `git apply`; their sha256 are in the manifest under
`pins`):

| Tree | Patches |
|---|---|
| FEX | Unmodified upstream sources with pinned submodules |
| Wine | [ntdll-patch/arm64/steamclient.patch](../ntdll-patch/arm64/README.md): steamclient redirect in `dlls/ntdll/loader.c` |
| Wine | `0101`-`0111` from `<name>-patch/arm64/` (see [Wine patches](#wine-patches) for the order): the own host name answered locally in ws2_32 (`ws2_32-patch`), `wine_*` exports hidden on request (`hide-wine-exports-patch`), d3dx11 and d3dx9 stubs (`d3dx11-patch`, `d3dx9-patch`), the NGX signer check (`ngx-signer-patch`), SDL mappings from the registry in winebus (`winebus-patch`), following the default output device and a shorter CoreAudio device buffer (no crackling) in winecoreaudio, mmdevapi and winmm (`winecoreaudio-patch`, `mmdevapi-patch`) |
| SDL | `winemac-patch/sdl2-iokit-gamepad-collection`, `sdl2-iousb-xinput`, `sdl2-iokit-unsigned-axes` (the WineCX engine's SDL patches) |

DXMT, FreeType, libpng, Brotli, GnuTLS, libtasn1, Nettle, GMP, wine-mono, Gecko and the media
stack are unmodified.

The build also writes `bridgeplay-arm64-engine-12.0-source.tar.xz`, the corresponding source
to publish on the same release as the engine (sha256 and size in the manifest as
`source_sha256` and `source_bytes`). It holds Wine at the pinned commit, FEX at the pinned
commit with its submodules (without the three `External/fex-*-bins` test-binary repositories),
DXMT at `ca4f7fb` with its submodules, the FreeType, libpng and Brotli release tarballs the
Homebrew bottles were built from, the GnuTLS, libtasn1, Nettle, GMP and SDL release tarballs
(`libraries/`), the wine-mono and Gecko source packages (`addons/`) and, for builds with media,
the media stack's release tarballs (`media/`). Its `SOURCES.txt` maps each part to the binaries.

From the extracted source directory, run the [build command](#build). The archive keeps
the build and signing scripts in `scripts/`, Wine patches in `*-patch/arm64/` and SDL2 patches
in `winemac-patch/`. Builds with media also include `scripts/build-arm64-media.sh`.

## Media

`scripts/build-arm64-media.sh` builds what Wine's media code links. The build runs it as
described in [Media stack](#media-stack).

- **Components.** GStreamer 1.28.10, GLib 2.88.4 and a decode-only LGPL FFmpeg 7.1.6, plus
  libffi, PCRE2, proxy-libintl, ORC, libogg and libvorbis.
- **Where it goes.** `lib/external` gets the libraries, and `lib/external/gstreamer-1.0`
  gets 22 plugins. GStreamer finds the plugins next to `libgstreamer-1.0` on its own, with no
  environment variable and no plugin scanner.
- **What Wine builds against it:**
  - `winegstreamer`: Media Foundation's default byte-stream handlers and decoders, and the
    DirectShow parsers;
  - `winedmo`: Wine's FFmpeg demuxer. It is used only when
    `HKCU\Software\Wine\MediaFoundation\DisableGstByteStreamHandler` is 1, and it can't play
    HEVC or MPEG-4 Part 2.
- **Decoding.** decodebin prefers VideoToolbox (`vtdec_hw`) for H.264, HEVC and VP9
  profile 0. gst-libav decodes everything else: AAC, MP3, WMV, WMA, VC-1, VP8, MPEG-1/2,
  MPEG-4 Part 2, Opus, Cinepak and Indeo. libvorbis decodes Vorbis.
- **Pins and checks.** Every tarball is pinned by URL and sha256. The script stops if FFmpeg
  would be GPL or non-free, or would enable an encoder or muxer, or if a requested decoder is
  missing.
