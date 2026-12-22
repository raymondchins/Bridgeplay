#!/usr/bin/env python3
# Print "<arch> <hash>" for a PE file

import hashlib
import struct
import sys

MACHINE = {0x014C: "i386", 0x8664: "x86_64"}


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: pe-info.py <pe-file>")

    with open(sys.argv[1], "rb") as f:
        data = bytearray(f.read())
    if len(data) < 0x40 or data[:2] != b"MZ":
        sys.exit(f"{sys.argv[1]}: not a PE file")

    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if pe + 24 > len(data) or data[pe:pe + 4] != b"PE\0\0":
        sys.exit(f"{sys.argv[1]}: not a PE file")

    machine = struct.unpack_from("<H", data, pe + 4)[0]
    for off in (pe + 8, pe + 24 + 64):
        if off + 4 <= len(data):
            data[off:off + 4] = b"\0\0\0\0"

    print(MACHINE.get(machine, hex(machine)), hashlib.sha256(data).hexdigest()[:16])


if __name__ == "__main__":
    main()
