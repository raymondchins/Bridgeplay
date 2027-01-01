# Architecture

Bridgeplay has three moving parts: an app that sets everything up, a dylib that runs inside
the Mac Steam client, and patched Wine engines that run the games. This page says what
each folder is, which process it ends up in, and where new code belongs.

## Components

| Folder | Runs in | How it gets there |
|---|---|---|
| `app/` | The Bridgeplay app (SwiftUI, Sparkle updates); also a CLI (`--install-into-steam`, `--setup-winecx`, `--remove-everything`, `--uninstall-plan`, `--verify-uninstall`, `--rebuild-prefix`, …) and the native installer | The user drags it from `Bridgeplay.dmg` to `/Applications`, or `Bridgeplay Installer.app` puts it there |
| `dylib/` (`notproton.dylib`: hooks, signature resolver, Steam web UI patches, compat tool registration, the run script `feats/compat_run.sh`) | The Steam client (`steam_osx`) and Steam Helper | The app copies it into `Steam.app/Contents/MacOS`, sets `DYLD_INSERT_LIBRARIES` in Steam's Info.plist and re-signs Steam |
| `signatures/macos.arm64/` | Data the dylib reads to find Steam functions | Copied to Application Support; the highest-numbered file wins |
| `lsteamclient/`, `steam-shim/` | Wine: the steamclient bridge and the Windows `steam.exe` | Built against the Wine tree in `bridge/`, shipped in the app payload, put into runners |
| `ntdll-patch/` | Detours patched into the engine's `ntdll.dll` | Prebuilt `detour*.bin` in the app's Resources, applied by `NtdllPatcher.swift` |
| `win32u-patch/`, `winemac-patch/`, `winebus-patch/`, `winecoreaudio-patch/`, `mmdevapi-patch/`, `wined3d-patch/`, `ws2_32-patch/`, `ngx-signer-patch/`, `d3dx11-patch/`, `d3dx9-patch/`, `hide-wine-exports-patch/` | Replacement Wine files inside the engine | Rebuilt binaries are committed in the app's Resources and copied over the engine at setup |
| `winecx-gptk-patches/` | winecx-gptk's own patches, copied unchanged | Applied before Bridgeplay's patches when the WineCX 11.23 files are built |
| `nvapi-shim/` | Windows `nvapi64.dll` in the game, in front of Apple's nvapi: reports a newer NVIDIA driver so games offer DLSS | Prebuilt in the app's Resources |
| `hwgl-shim/` | 32-bit Windows `opengl32.dll` for OpenGL games that need a compatibility context (`HWGL_SHIM=1`, see its README) | Prebuilt in the app's Resources |
| `rockstar-shim/` | Windows `version.dll` for the Rockstar Games Launcher and GTA (`ROCKSTAR_SHIM=1`, see its README) | Prebuilt in the app's Resources |
| `int2e-shim/` | Windows `version.dll` forwarding VMProtect / direct `int 0x2e` syscalls to Wine (`INT2E_SHIM=1`, see its README) | Prebuilt in the app's Resources |
| `d3d12-stub/` | Windows `d3d12.dll` in the game under DXMT on a D3DMetal engine (creates no device, so games fall back to D3D11) | Prebuilt in the app's Resources |
| `discord-bridge/` | Windows `discord-bridge.exe` in the game's prefix: bridges the game's Discord IPC named pipes to the Mac helper | Prebuilt in the app payload with the helpers |
| `overlay-shim/` | Mac dylib in the game process (HDR, Metal 4, frame generation, the performance overlay, frame rate limit, scaling filter and in-game quick settings) | `DYLD_INSERT_LIBRARIES` from the run script, or loaded by lsteamclient |
| `native-launch/` (`np-native`), `native-shim/` (`libnp_gamepad.dylib`) | Native Mac games | A Steam launch option re-execs the game with the shim inserted |
| `helpers/` | Small CLIs the dylib and run script call (`iconmaker`, `appinfo`, `discord-presence`) | Application Support |
| `gamefixes/` | Per-game defaults read by the run script | Bundled in the app payload and the installer |
| `pause-list/` | The signed list of Steam builds on which Bridgeplay stays off | Signed by `.github/workflows/pause-list.yml` onto the `pause-list` release; the dylib fetches it at Steam start |
| `installer/` | `Bridgeplay-Installer.zip`: GPTK, DXMT, DXVK and default configs, plus the older `Install.command` | Zipped by `scripts/package-installer.sh` |
| `bridge/`, `scripts/`, `fonts/`, `compat/`, `vendor/` | Build tooling, the Proton font build, the compatibility table, vendored code | Build time only |

## How it fits together

1. The app patches Steam, clones and patches the Wine runners, and re-applies its patch
   when Steam updates itself.
2. Steam starts with the dylib, which registers the `bridgeplay-proton-*` compatibility
   tools, so Windows games show Install and Play like Mac games.
3. Steam launches a Windows game through the `run` script, which picks the engine
   (WineCX with D3DMetal, DXMT or DXVK), applies the game's gamefixes and injects the
   game-side shims.

## Where new code goes

| Change | Folder |
|---|---|
| Setup, Status, prefixes, updates | `app/` |
| Something Steam does or shows | `dylib/` (and `signatures/` when it needs a new Steam function) |
| How a game is launched, per-game environment | `dylib/feats/compat_run.sh`, `gamefixes/` |
| A fix inside Wine | The matching `*-patch/` folder: a patch plus a README with the build recipe and sha256 pins, then the rebuilt binary in the app's Resources |
| Something inside the game process on the Mac side | `overlay-shim/` |
| Native Mac games | `native-launch/`, `native-shim/` |
| Discord Rich Presence | `discord-bridge/`, `helpers/discord_presence.swift`, `dylib/feats/compat_run.sh` |

## Naming

Runtime identifiers kept their NotProton names: `notproton.dylib`, `NOTPROTON_*` variables,
the launcher bundle ids `com.notproton.launcher.<appid>`, the `NotProtonVersion` plist key and
the prefix markers (`notproton-build`, `notproton-backend`). Renaming them would need another
migration. Paths, logs, Steam tools and signing identifiers use `bridgeplay` since the 3.0.0
rename ([RELEASING.md](RELEASING.md#the-300-rename)).
