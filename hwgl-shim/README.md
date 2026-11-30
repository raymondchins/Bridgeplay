# hwgl-shim

32-bit `opengl32.dll` for OpenGL 3.x Windows games that need a compatibility context, staged by
the run script when a game's conf says `HWGL_SHIM=1` (`gamefixes/244160.conf`).

This is [hwgl](https://github.com/Ishayu/homeworld-remastered-macos-fix) by Ishayu (commit
`9507114`), MIT license ([LICENSE](LICENSE)). Bridgeplay has enlarged the rewritten WGL
attribute buffer in `hwgl.c` and adapted `build.sh` to build the DLL only.

macOS offers legacy OpenGL 2.1 or forward-compatible core 3.2-4.1. The shim forwards every
export to Wine's `opengl32.dll` and changes three things:

- `wglCreateContextAttribsARB`: a 3.x request becomes forward-compatible core 3.2+.
- `wglCreateContext`: returns a core context, so function pointers looked up during a game's
  bootstrap match the context it renders with.
- `glGetString(GL_EXTENSIONS)`: built from `glGetStringi` when the driver returns NULL.

The run script copies it beside the game's exe (`HWGL_SHIM_DIR` inside the install folder),
never into `system32`, and adds `opengl32=n,b`. An `opengl32.dll` already there is moved to
`opengl32.dll.bridgeplay-orig` and put back when the key is off or the engine has no shim.
The run script knows a staged copy by the `hwgl: ` prefix of its log messages, so keep that
string in every build.

## Build

    hwgl-shim/build.sh    # needs brew install llvm lld

Built with Homebrew clang 23.1.6; the build is reproducible with the same toolchain. Copy
`opengl32.dll` to `app/Sources/BridgeplayApp/Resources/opengl32-hwgl-shim.dll` and update its
sha256 in `FreeEngineWinecx.swift`, `docs/WINECX.md` and `NOTICE`.
