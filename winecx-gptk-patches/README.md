# winecx-gptk-patches

The seven patches dappermint/winecx-gptk's CI applies to winecx before it builds runtime 4.9.0
(`patches/` at winecx-gptk `a3346710023b42fd169409b8c43e202cb9fafcbc`, applied in file order
with `git -C winecx apply`), copied here unchanged. Bridgeplay's WineCX 11.23 binaries are
built from winecx `aa8cf4ad623fcd7ae7b822bbba7a147bd96b4f27` with these applied first, then
Bridgeplay's own patch, so each one carries the same fixes as the runtime file it replaces.
The table lists which patches are in each rebuilt file:

| Patch | Author | Shipped in |
|---|---|---|
| `0001` ntdll, kernelbase: keep the fiber pointer at gs:0x20 on macOS | Hetthicker | `kernelbase-winecx-11.23.dll`, `ntdll-winecx-11.23.so` |
| `0005` winecoreaudio: move shared render streams to the new default output device | Adam Franke (frankea) | `winecoreaudio-winecx-11.23.so` |
| `0006` mmdevapi: mix static spatial audio objects down to the endpoint speakers | Adam Franke (frankea) | `mmdevapi-winecx-11.23{,-i386}.dll` |
| `0002` gdi32: D3DKMTSetProcessSchedulingPriorityClass stubs | Adam Franke (frankea) | none (runtime's own gdi32) |
| `0003` ntdll: translate the received TOS and TTL control messages on macOS | Suresh Hemal | `ntdll-winecx-11.23.so` |
| `0007` ntdll: exit when wineserver is gone during msync waits | Adam Franke (frankea) | `ntdll-winecx-11.23.so` |
| `0008` mfreadwrite: deliver the transform sample when its output is shared | Adam Franke (frankea) | none (runtime's own mfreadwrite) |

Each patch changes Wine source files and keeps their license, LGPL-2.1-or-later
([LICENSE.wine](../LICENSE.wine)); the authors are in each file's `From:` line. winecx-gptk
carries no license file of its own. There is no `0004` in that commit.

Don't edit them: a new runtime gets a fresh copy from its winecx-gptk commit. The build is in
[docs/WINECX.md](../docs/WINECX.md) (Building the 11.23 files).
