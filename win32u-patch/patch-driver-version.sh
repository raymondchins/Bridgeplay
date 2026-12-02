#!/bin/sh
# Rebuilds app/Sources/BridgeplayApp/Resources/win32u-winecx-<build>.so from a runtime's
# win32u.so: 4.7.3's (winecx e0aa380) gives the 11.17 file, 4.9.0's (winecx aa8cf4a) the
# 11.23 one, picked by the input's sha256. Its driver_vendor_to_version() reports NVIDIA as
# "35.0.15.6094" (560.94) in the display class key's DriverVersion; games that read it
# (Source 2 / Deadlock) call that out of date and hide DLSS behind the NVIDIA identity
# D3DMetal is given. The one copy of the string becomes "35.0.15.9541" (595.41, the
# version nvapi-shim reports), same length, and so does the DirectX key's QWORD
# DriverVersion (35.0.15.8180), then the file is signed ad hoc with its original identifier.
set -eu
src=${1:?usage: patch-driver-version.sh <runtime lib/wine/x86_64-unix/win32u.so>}
case "$(shasum -a 256 "$src" | cut -d' ' -f1)" in
	5ea985227c89b57e5f48d7422059db933d32a213e172577d68e4415d6f7c2a71) build=11.17 ;;
	aa72a929250fbcc12c2eaed582cd6ee3d0b0967bce33667248182b3278f53954) build=11.23 ;;
	*) echo "not runtime 4.7.3's or 4.9.0's win32u.so" >&2; exit 1 ;;
esac
out="$(cd "$(dirname "$0")/.." && pwd)/app/Sources/BridgeplayApp/Resources/win32u-winecx-$build.so"
ident=$(codesign -dv "$src" 2>&1 | sed -n 's/^Identifier=//p')
python3 - "$src" "$out" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
import struct
old, new = b'35.0.15.6094\x00', b'35.0.15.9541\x00'
assert data.count(old) == 1
data = data.replace(old, new)
# HKLM\Software\Microsoft\DirectX\<luid>\DriverVersion, a QWORD immediate: 35.0.15.8180
# (581.80) becomes 35.0.15.9541 too, so every place a game reads the version agrees.
old, new = struct.pack('<Q', 0x230000000f1ff4), struct.pack('<Q', 0x230000000f2545)
assert data.count(old) == 1
open(sys.argv[2], 'wb').write(data.replace(old, new))
PY
codesign -fs - -i "$ident" "$out"
shasum -a 256 "$out"
