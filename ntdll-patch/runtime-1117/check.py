"""Run with python3 ntdll-patch/runtime-1117/check.py <run-directory> <stock-ntdll.so>."""
from pathlib import Path
import subprocess
import sys
import tempfile

run, stock = map(Path, sys.argv[1:])
baseline = run / "baseline.so"
candidate = run / "ntdll-winecx-11.17.so"


def read(*args):
    return subprocess.check_output(args, text=True)


def interface(path):
    commands = read("otool", "-l", path).splitlines()
    return (
        read("lipo", "-archs", path),
        read("otool", "-L", path).splitlines()[1:],
        [s.strip() for s in commands if s.strip().startswith(("minos ", "path "))],
        sorted(read("nm", "-gjU", path).splitlines()),
        sorted(read("nm", "-ju", path).splitlines()),
    )


def unsigned(path):
    with tempfile.TemporaryDirectory(dir=run) as folder:
        copy = Path(folder) / "ntdll.so"
        copy.write_bytes(path.read_bytes())
        subprocess.run(["codesign", "--remove-signature", copy], check=True)
        return copy.read_bytes()


assert unsigned(stock) == unsigned(baseline), "Unpatched rebuild differs from stock"
assert interface(stock) == interface(baseline) == interface(candidate)
subprocess.run(["codesign", "--verify", "--strict", candidate], check=True)
assert b"wineserver is gone, exiting" not in baseline.read_bytes()
assert b"wineserver is gone, exiting" in candidate.read_bytes()

# Exercise the actual return handling with controlled Mach results, without a server.
src = (run / "winecx/dlls/ntdll/unix/msync.c").read_text()
branch = src.split("mr = server_register_wait(", 1)[1].split(";", 1)[1].split("/* The server moves", 1)[0]
program = """
#include <mach/message.h>
#include <stdlib.h>
#define ERR(...) ((void)0)
#define abort_process exit
#define STATUS_PENDING 2
int main(int argc, char **argv) {
    mach_msg_return_t mr = argc == 1 ? MACH_MSG_SUCCESS :
                           argc == 2 ? MACH_SEND_INVALID_DEST : MACH_SEND_TIMED_OUT;
""" + branch + """
    return 0;
}
"""
probe = run / "msync-test"
subprocess.run(["clang", "-x", "c", "-", "-o", probe], text=True, input=program, check=True)
for result in range(3):
    assert subprocess.run([probe] + ["arg"] * result).returncode == result
print("Mach-O interface, signature, success, dead server and other send error passed")
