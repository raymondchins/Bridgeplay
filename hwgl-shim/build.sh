#!/bin/sh
# Builds hwgl-shim/opengl32.dll (32-bit PE, freestanding) with LLVM: brew install llvm lld.
#   LLVM=/path/to/llvm/bin LLD=/path/to/lld-link hwgl-shim/build.sh
set -eu
cd "$(dirname "$0")"

LLVM="${LLVM:-/opt/homebrew/opt/llvm/bin}"
LLD="${LLD:-/opt/homebrew/opt/lld/bin/lld-link}"
TARGET=i686-pc-windows-msvc

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

python3 -B gen_stubs.py "$out"

cat > "$out/kernel32.def" <<'DEF'
LIBRARY kernel32.dll
EXPORTS
LoadLibraryA@4
GetProcAddress@8
GetSystemDirectoryA@8
OutputDebugStringA@4
GetProcessHeap@0
HeapAlloc@12
HeapFree@12
AcquireSRWLockExclusive@4
ReleaseSRWLockExclusive@4
DEF
"$LLVM/llvm-dlltool" -m i386 -k -d "$out/kernel32.def" -l "$out/kernel32.lib"

"$LLVM/clang" --target=$TARGET -O2 -ffreestanding -fno-builtin -fno-stack-protector \
  -mno-stack-arg-probe -Wall -Wextra -c hwgl.c -o "$out/hwgl.obj"
"$LLVM/clang" --target=$TARGET -c "$out/stubs.S" -o "$out/stubs.obj"

# /timestamp:0 keeps the build reproducible.
"$LLD" /nologo /dll /machine:x86 /nodefaultlib /entry:DllMain /subsystem:windows /safeseh:no \
  /timestamp:0 /def:"$out/opengl32.def" /out:opengl32.dll /implib:"$out/opengl32.lib" \
  "$out/hwgl.obj" "$out/stubs.obj" "$out/kernel32.lib"

shasum -a 256 opengl32.dll
