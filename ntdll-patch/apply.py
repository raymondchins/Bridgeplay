#!/usr/bin/env python3
# Development tool. The real patcher lives in the app (NtdllPatcher.swift).
# This is the original Python version, kept for validating patches against
# new CrossOver builds.
import hashlib
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from resolve import PE, SECTION_FLAGS, SECTION_NAME, SECTION_SIZE, resolve, shell_vars  # noqa: E402

# A new build needs its ntdll hash added here and in build-ntdll.sh.
PAYLOAD_BY_CLEAN_SHA = {
    "04c7200b6645decb7c2d1ba6b0195abc9af83257072558d11aa72cc067ac3377": "detour2.bin",
    "94cc7c14c1e9dcf58ef501015c115f8405c73b2a65cefe31faa5d9e47f36e58b": "detour32.bin",
    "f4fa556a3dc20f6e966a803f5de554359227a61a24cd5b5a2ad88a427ceeec58": "detour2-fex.bin",
    "09474795d6f306163cebab6429819999fcff50e07dbc4b067a90ec4f74a3a7d7": "detour32-fex.bin",
    "7823d71fbce6c9947163bf8b96beb299eabb02878245bcaf6759f2a22e81f071": "detour64-fex.bin",
    "6dff64c00793ce92124f1316985c63783f539f26b392975c70f57637458d2387": "detour2-cx26.bin",
    "2c60ee6b00dd13b7f6cb11017778a041ba6a321eaea194f1fa0dca7eab8403e2": "detour32-cx26.bin",
    "5b388fd48823e905616432fba627eb48f68dc14383963bb213d55db3f691b1b9": "detour2-41069.bin",
    "e7da2a712870222942ef27a80b3bf4fa70fc8545dd1a64bdc7f2fa24a38debc3": "detour32-41069.bin",
    "1b02dcf6ad9d9490870f1127a421c4c0d1471c65ec1574e1e84c05d69801ac7e": "detour2-fex-41069.bin",
    "66b1a244a611795c59a93a9491d17f36c98cd8db9be495004a37864e0e5ed4a5": "detour32-fex-41069.bin",
    "77ca83b2e1a3a1242f9d2d8868328262b2bcfc3f59bacf8b9389ea7e797ea852": "detour64-fex-41069.bin",
    "5710d16382c7a822ed8b1cba58d95fd86fe01905f039c296ca7224abff8f98e8": "detour2-winecx-11.15.bin",
    "e1b208073c804a443e64ada577899d96a5c8eaee435813e4a30e0d143bca6e3c": "detour32-winecx-11.15.bin",
    "8b32c9f6f71b4f15fcaccb19b0f2adab9391ae73ad539cae9e136f8ee7d24128": "detour2-winecx-11.17.bin",
    "cc8a9035cea0e26c5d333ef220f1becefc27ae44d2cdcdaea3278e8739d26fd9": "detour32-winecx-11.17.bin",
    "a444ced659a870557bf167dda8704f566cdc2a8c676657232e56e7bb8d7fb534": "detour2-winecx-11.23.bin",
    "65e02a40cb24f6111d97d15b725440b4370c7b4f1803b588520dfdb46a38ef62": "detour32-winecx-11.23.bin",
    "f489347e59d4e8b43c2b0d2abbff9ee31e2059d45fd75fc04e2f4c0d8b04464a": "detour2-41073.bin",
    "5249b95eea6df765257b2e5212831f511d8f66134abe3c231b8e73d8f5b4707e": "detour32-41073.bin",
    "3d24426735defd222fd9518b094b738dc1c12afd13efc41a855013ed0f825129": "detour2-fex-41073.bin",
    "3ee764335e50709285361e2542731385f0b06e593a76aa84a3c328c278164c4f": "detour32-fex-41073.bin",
    "a6678f9d0818e1cdb325e1ce8a07a540433f544b6f756c52a6ab1cfd3f632408": "detour64-fex-41073.bin",
    "ef878e75661de8d955a42dc2fc76a84ca95574d48923dfc7f3f7db04a4d4f2b6": "detour2-fex-41303.bin",
    "4e8d8b4b54da99252423c7967d779d34976620a56bedaec38529d1f4b710f26a": "detour32-fex-41303.bin",
    "3c2d6459113d4418a1135d7d5afe3a47c4a8c017aec389a987efa991bfeceda8": "detour64-fex-41303.bin",
    "682181234a55f5b7eed5b2ffa691fbdef1b488734337ef67ea7b5ce17adf43a2": "detour2-winehq-11.15.bin",
    "49396e7ad804a5345b1b968d02fdb6697ddbb7428e61e20e62806c50c37589d1": "detour32-winehq-11.15.bin",
}

# In-place rewrites of Wine's own code as (rva, old, new), copied from the `fixes` of the same
# NtdllPatch in the app, which says what they do. tests/test_apply.py compares the two.
FIXES_BY_PAYLOAD = {
    "detour2-winecx-11.17.bin": [
        (0x3eed4,
         "498b0a498b420849c742100000000048894108498b0a48890881fa00010000746b89d083"
         "c201418b4a184d89da48894cc440",
         "498b0a498b42084889410848890881fa00010000747689d083c201418b4a1848894cc440"
         "49c74210000000004d89da0f1f00"),
        (0x3ef90,
         "e965ffffff",
         "e95affffff"),
        (0x3f074,
         "4d8b4108418b491849c74110000000004c894008498b01498900",
         "4d8b4108418b49184c89400849890049c74110000000000f1f00"),
    ],
    "detour32-winecx-11.17.bin": [
        (0x394af,
         "8b068b5604c74608000000008950048b0689028b85f0fbffff3d000100000f849d000000"
         "89c283c0018985f0fbffff8b760c89b495f4fbffff",
         "8b068b560489500489028b85f0fbffff3d000100000f84a600000089c283c0018985f0fb"
         "ffff8b460c898495f4fbffffc74608000000006690"),
        (0x395b1,
         "e928ffffff",
         "e91fffffff"),
        (0x3967f,
         "8b5f048b4f0cc74708000000008958048b078903",
         "8b5f048b4f0c8958048903c74708000000006690"),
    ],
}

KNOWN_MACHINES = (0x8664, 0x14c, 0xaa64)


def default_payload(src):
    """The payload for a known clean ntdll. Any other input is refused, also when a
    payload is passed: a patched or unknown ntdll must not be patched again."""
    with open(src, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    if digest in PAYLOAD_BY_CLEAN_SHA:
        return PAYLOAD_BY_CLEAN_SHA[digest]
    raise SystemExit(f"{src}: sha256 {digest} matches no known clean ntdll; "
                     f"add a new build's hash to PAYLOAD_BY_CLEAN_SHA first")


def append_section(pe, d, r):
    """Grows the image by one executable section and returns its file offset."""
    import struct
    raw = r['rawOffset']
    e = struct.unpack_from('<I', d, 0x3c)[0]
    d[pe.table_end:pe.table_end + 40] = struct.pack(
        '<8sIIIIIIHHI', SECTION_NAME, SECTION_SIZE, r['caveRVA'], SECTION_SIZE, raw,
        0, 0, 0, 0, SECTION_FLAGS)
    struct.pack_into('<H', d, e + 6, struct.unpack_from('<H', d, e + 6)[0] + 1)
    struct.pack_into('<I', d, pe.opt + 56, r['caveRVA'] + SECTION_SIZE)
    d.extend(b"\0" * (raw + SECTION_SIZE - len(d)))
    return raw


def main():
    if len(sys.argv) < 2:
        raise SystemExit(f"usage: {sys.argv[0]} <src ntdll.dll> [dst] [payload.bin]")
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else "ntdll.dll.patched"
    here = os.path.dirname(os.path.abspath(__file__))

    r = resolve(src)
    v = shell_vars(src)
    if r['machine'] not in KNOWN_MACHINES:
        raise SystemExit(f"{src}: machine {r['machine']:#x} carries no detour")
    known_payload = default_payload(src)
    payload_path = sys.argv[3] if len(sys.argv) > 3 \
        else os.path.join(here, known_payload)
    detour = open(payload_path, "rb").read()
    payload_rva = int(v['NP_PAYLOAD_RVA'], 16)
    fill = r['fill']
    sites = r.get('sites') or [r]

    pe = PE(src)
    d = bytearray(pe.d)
    if r['placement'] == 'section':
        cave_off = append_section(pe, d, r)
    else:
        cave_off = pe.off(payload_rva)

    if any(b != fill for b in d[cave_off:cave_off + len(detour)]):
        raise SystemExit(f"cave at {cave_off:#x} is not {fill:#02x} pad for {len(detour)} bytes")
    d[cave_off:cave_off + len(detour)] = detour

    hooks = []
    for site in sites:
        bm_off = pe.off(site['hookRVA'])
        stolen = bytes.fromhex(site['stolen'])
        if d[bm_off:bm_off + len(stolen)] != stolen:
            raise SystemExit(f"unexpected hook site at {site['hookRVA']:#x}: "
                             f"{d[bm_off:bm_off + len(stolen)].hex()}")
        if r['machine'] == 0xaa64:
            rel = payload_rva - site['hookRVA']
            if rel % 4 or not -(1 << 27) <= rel < (1 << 27):
                raise SystemExit(f"cave is {rel:#x} from the hook, out of bl range")
            patch = (0x94000000 | ((rel >> 2) & 0x03ffffff)).to_bytes(4, 'little')
        else:
            # E9 rel32 to the shim at the payload start
            rel = payload_rva - (site['hookRVA'] + 5)
            patch = b"\xE9" + rel.to_bytes(4, 'little', signed=True) + b"\xCC" * (len(stolen) - 5)
        assert len(patch) == len(stolen)
        d[bm_off:bm_off + len(patch)] = patch
        hooks.append((site, bm_off, rel, stolen))

    fixes = FIXES_BY_PAYLOAD.get(known_payload, [])
    for rva, old, new in fixes:
        old, new = bytes.fromhex(old), bytes.fromhex(new)
        off = pe.off(rva)
        if len(new) != len(old) or d[off:off + len(old)] != old:
            raise SystemExit(f"unexpected fix site at {rva:#x}: {d[off:off + len(old)].hex()}")
        d[off:off + len(new)] = new

    # patch in memory and write once, like a pro
    tmp = dst + ".tmp"
    with open(tmp, "wb") as f:
        f.write(d)
    os.replace(tmp, dst)

    print(f"patched {src} -> {dst}")
    print(f"  payload {os.path.basename(payload_path)}, {len(detour)} bytes at rva "
          f"{payload_rva:#x} (off {cave_off:#x}), cave pad {fill:#02x}")
    for site, bm_off, rel, stolen in hooks:
        print(f"  hook {site['hookRVA']:#x} (off {bm_off:#x}) branch rel {rel:#x} to cave "
              f"entry, stolen {stolen.hex()}")
    for rva, old, _ in fixes:
        print(f"  fix {rva:#x}, {len(old) // 2} bytes rewritten")
    print(f"  sha256 {hashlib.sha256(d).hexdigest()}")


if __name__ == "__main__":
    main()
