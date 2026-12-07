# hwgl-shim

32-bit `opengl32.dll` for OpenGL 3.x Windows games that need a compatibility context, staged by
the run script when a game's conf says `HWGL_SHIM=1` (`gamefixes/244160.conf`).

This is [hwgl](https://github.com/Ishayu/homeworld-remastered-macos-fix) by Ishayu (commit
`9507114`), MIT license ([LICENSE](LICENSE)). Bridgeplay enlarged the rewritten WGL
attribute buffer and adapted the extension cache and forwarding stubs for context isolation
and concurrent queries; `build.sh` builds the DLL only.

macOS offers legacy OpenGL 2.1 or forward-compatible core 3.2-4.1. The shim forwards every
export to Wine's `opengl32.dll` and changes three things:

- `wglCreateContextAttribsARB`: a 3.x request becomes forward-compatible core 3.2+.
- `wglCreateContext`: returns a core context, so function pointers looked up during a game's
  bootstrap match the context it renders with.
- `glGetString(GL_EXTENSIONS)`: built from `glGetStringi` when the driver returns NULL,
  cached per context until that context is deleted.

The run script copies it beside the game's exe (`HWGL_SHIM_DIR` inside the install folder),
never into `system32`, and adds `opengl32=n,b`. An existing lowercase `opengl32.dll`
with different contents is moved to
`opengl32.dll.bridgeplay-orig` and put back when the key is off, the engine has no shim or
`HWGL_SHIM_DIR` names another folder. Per-folder `.bridgeplay-hwgl-shim.*.record` files in
the install folder are the only account of what is Bridgeplay's there: the relative folder,
the hash of the backup and of the staged copy, and a journal line while a file is being
moved. Every move goes through `hwgl_swap` in `dylib/feats/compat_run.sh`: one file at a
time, through `opengl32.dll.bridgeplay-swap`, with `renameatx_np(RENAME_EXCL)` (via
`/usr/bin/perl`), so nothing at a destination is ever replaced and no link is followed. A
launch killed mid-move is finished or undone by the next one from the journal alone. Volumes
that can't rename that way (exFAT, FAT) are left alone, so the game runs without the shim
there. An untracked DLL with identical contents or a differently cased name is left in
place. A launch holds an in-use mark until it exits, so other launches sharing the
installation can reuse the same copy and defer replacement or cleanup. Recovery records for
unavailable folders or backups blocked by a newer DLL stay for a later launch.

`make hwglcheck` runs `attribcheck.c`, the attribute rewrite at its longest list under
AddressSanitizer.

## Build

    hwgl-shim/build.sh    # needs brew install llvm lld

Built with Homebrew clang 23.1.6; the build is reproducible with the same toolchain. Copy
`opengl32.dll` to `app/Sources/BridgeplayApp/Resources/opengl32-hwgl-shim.dll` and update its
sha256 in `FreeEngineWinecx.swift`, `docs/WINECX.md` and `NOTICE`.
