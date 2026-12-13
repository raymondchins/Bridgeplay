# ntdll-patch/arm64/

The steamclient redirect for the Bridgeplay ARM64 (FEX) engine, as a Wine source patch.

The other engines get it as a binary detour in a cave of their `ntdll.dll` (`../detour.c`,
`../detour32.c`), because their Wine is CrossOver's build. The ARM64 engine's Wine is built
from source by `scripts/build-arm64-engine.sh`, so the same behaviour goes into
`dlls/ntdll/loader.c` instead. That covers the native arm64 and ARM64EC halves of the ARM64X
`aarch64-windows/ntdll.dll` and the WOW64 `i386-windows/ntdll.dll` at once, with no per-build
hook sites, resolver pins or app-side payloads. The engine ships its `ntdll.dll` already
patched, so `NtdllPatcher` has nothing to do for it.

## What it does

`build_module` calls `redirect_steamclient` for every image it maps, after relocation and
before imports are resolved. For Steam's own Windows `steamclient64.dll` (x86-64) or
`steamclient.dll` (i386), which a game's `steam_api` loads by full path from the Steam
folder, it loads `lsteamclient.dll` and overwrites each export the two share with a jump to
lsteamclient's (`movabs rax` / `mov eax`, then `jmp`). It flushes the instruction cache, so
FEX drops any translation of the rewritten code.

| Image | Imports | DllMain |
|---|---|---|
| `steamclient64.dll` | resolved, as with `../detour.c` | rewritten to `return TRUE` |
| `steamclient.dll` | not resolved (`LDR_DONT_RESOLVE_REFS`), as with `../detour32.c` | not called |
| `gameoverlayrenderer.dll`, 32-bit (untested) | resolved | not called (entry point cleared) |

It is all or nothing. Every site it would write (the exports and, for `steamclient64.dll`,
the entry point) is made writable first. If one can't be (`NtProtectVirtualMemory` fails), or
memory for the list runs out, nothing is written and the image loads unchanged: its own
DllMain runs and its imports resolve, so a half-redirected image never runs with DllMain
skipped. The same happens without `lsteamclient.dll`, with one of the wrong machine, or when
the two share no export.

## Which files the engine needs at run time

Measured with `smoke/smoke.sh`:

- 64-bit games: `lsteamclient.dll` (x86-64) and `lsteamclient.so` (arm64) in the Steam folder,
  found through `WINEDLLPATH`, as `compat_run.sh` stages them. The ARM64EC loader looks for
  builtins only in `lib/wine/aarch64-windows`, so `lib/wine/x86_64-windows/lsteamclient.dll`
  is never loaded; only the runner check asks for it.
- 32-bit games: `lib/wine/i386-windows/lsteamclient.dll` and
  `lib/wine/aarch64-unix/lsteamclient.so` in the engine, as `RunnerPatcher` installs them.
  Without them `steamclient.dll` stays unredirected.

The bridge's `aarch64-unix/lsteamclient.so` (built by `make bridge`) resolves every symbol it
imports from this engine's `ntdll.so`, and the bridge's PE halves resolve theirs from its
`ntdll.dll`, so lsteamclient itself needs no rebuild.

## Build

`scripts/build-arm64-engine.sh` applies `*.patch` here to its Wine checkout (athei/wine
`af7a71d`):

```sh
for p in "$REPO"/ntdll-patch/arm64/*.patch; do
  git -C "$SRC/wine" apply --whitespace=nowarn "$p" || die "$(basename "$p") does not apply"
done
```

The patched `ntdll.dll` hashes are then the engine's: they are pinned in the engine manifest,
not in `NtdllPatcher`. The build maps source and build paths with `-ffile-prefix-map`, so
`ntdll.dll` carries no checkout path.

## Test

`smoke/smoke.sh "<Bridgeplay ARM64.app>" <bridge dir> <new work dir>` needs no Steam: a fake
`steamclient.dylib` stands in for Steam's, so the test programs prove the path
x86-64 or i386 code → `steamclient(64).dll` export → `lsteamclient.dll` → `lsteamclient.so`
→ native `CreateInterface` → back, directly and through `steam.exe`. With llvm-mingw on
`PATH`:

```sh
ntdll-patch/arm64/smoke/smoke.sh "$ENGINE/Bridgeplay ARM64.app" \
  "$HOME/Library/Application Support/bridgeplay/bridge" /tmp/bp-steam-smoke
```

An engine without the patch fails all four cases. So does one whose redirect can't complete:
with the second site's `NtProtectVirtualMemory` forced to fail in a test build, all four
report `pipe=0` with Steam's own export bytes (`48 89 5c`, `55 8b ec`) and resolved imports,
the same as an unpatched engine, and nothing crashes. A game launched from Steam is still the
check that counts (see `../AGENTS.md`).
