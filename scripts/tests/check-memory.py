"""scripts/check must run a check again whenever something it read has changed, and never remember a failure."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
if sys.platform != "darwin":
    print("==> check-memory: skipped, scripts/check needs macOS")
    sys.exit(0)

MAKEFILE = """
ci-checks-source-list:
	@echo shell copied moved compiled absent filled listed fails skips
scriptcheck runcheck:
	@[ -z "$$(ls -A "$$HOME")" ]
shell:
	@sh read.sh
copied:
	@d=$$(mktemp -d) && ditto data "$$d/data" && grep -q good "$$d/data/copied.txt"; rc=$$?; rm -rf "$$d"; exit $$rc
moved:
	@mv data/moved.txt data/elsewhere.txt
compiled:
	@cc -fsyntax-only -Iinclude main.c && fixture-tool
absent:
	@[ ! -e forbidden.txt ]
filled:
	@test -s filled.txt
listed:
	@for f in $$(git ls-files 'data/*'); do cat "$$f" >/dev/null || exit 1; done
fails:
	@if grep -q bad fails.txt; then echo "FAIL: it says bad"; exit 1; fi
skips:
	@if grep -q missing skips.txt; then echo "==> skips: a tool not found, skipped"; fi
"""
FILES = {
    "Makefile": MAKEFILE, "read.sh": 'read -r line <"data/$(cat which.txt)"; [ "$line" = good ]\n', "which.txt": "read.txt\n",
    "data/read.txt": "good\n", "data/copied.txt": "good\n", "data/moved.txt": "x\n", "main.c": '#include "used.h"\nint x = USED;\n',
    "include/used.h": "#define USED 1\n", "fails.txt": "fine\n", "skips.txt": "fine\n", "unrelated.txt": "x\n",
    "filled.txt": "x\n",
}
ALL = {"scriptcheck", "runcheck", "shell", "copied", "moved", "compiled", "absent", "filled", "listed", "fails", "skips"}

with tempfile.TemporaryDirectory() as tmp:
    repo, tools, packages = (Path(tmp).resolve() / name for name in ("repo", "bin", "site-packages"))
    for name, text in FILES.items():
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text(text)
    (repo / "scripts").mkdir()
    (repo / "scripts/check").write_bytes((REPO / "scripts/check").read_bytes())
    (repo / ".gitignore").write_text("out/\n")
    subprocess.run(["git", "init", "-q", repo], check=True)
    tools.mkdir()
    packages.mkdir()
    tool = tools / "fixture-tool"
    tool.write_text("#!/bin/sh\nexit 0\n")
    tool.chmod(0o755)
    env = os.environ | {"BRIDGEPLAY_CHECK_HOME": f"{tmp}/home", "PATH": f"{tools}:{os.environ['PATH']}",
                        "PYTHONPATH": str(packages), "CHECK_JOBS": "8"}
    problems = []

    def expect(what, ran, code=0, **more):
        p = subprocess.run([sys.executable, "scripts/check"], cwd=repo, env=env | more, capture_output=True, text=True)
        got = {line.split()[1] for line in p.stdout.splitlines() if line.startswith("--> ")}
        if (got, p.returncode) != (set(ran), code):
            problems.append(f"{what}: ran {sorted(got)} with exit {p.returncode}, expected {sorted(ran)} with exit {code}\n{p.stdout}{p.stderr}")

    def write(name, text):
        (repo / name).write_text(text)

    expect("the first run", ALL)
    expect("nothing changed", ())
    expect("a variable of the caller changes nothing", (), CFLAGS="-Dint=")
    expect("another number of jobs", ALL, CHECK_JOBS="2")
    write("unrelated.txt", "y\n")
    expect("a file no check opened", ())
    write("data/read.txt", "bad\n")
    expect("a file read by a script", {"shell", "copied", "listed"}, 1)
    expect("a failure is not remembered", {"shell"}, 1)
    write("data/read.txt", "good\n")
    expect("back to what passed", ())
    write("which.txt", "copied.txt\n")
    expect("the file that names the file to read", {"shell"})
    write("data/copied.txt", "bad\n")
    expect("a file read through ditto, and by its new reader", {"shell", "copied", "listed"}, 1)
    write("data/copied.txt", "good\n")
    write("data/moved.txt", "y\n")
    expect("a file that was moved", {"copied", "moved", "listed"})
    write("include/used.h", "#define USED nothing\n")
    expect("a header", {"compiled"}, 1)
    write("include/used.h", "#define USED 1\n")
    write("forbidden.txt", "x\n")
    expect("a new file", ALL, 1)
    (repo / "forbidden.txt").unlink()
    expect("without it", ())
    write("filled.txt", "")
    expect("a file made empty", ALL, 1)
    write("filled.txt", "x\n")
    subprocess.run(["git", "add", "data"], cwd=repo, check=True)
    write("data/extra.txt", "x\n")
    subprocess.run(["git", "add", "data"], cwd=repo, check=True)
    (repo / "data/extra.txt").unlink()
    expect("a deleted file that Git still lists", ALL, 1)
    subprocess.run(["git", "rm", "-q", "--cached", "data/extra.txt"], cwd=repo, check=True)
    (repo / "link").symlink_to("/etc/hosts")
    expect("a link", (), 1)
    (repo / "link").unlink()
    (repo / "unrelated.txt").chmod(0o755)
    expect("a file made executable", ALL)
    write("skips.txt", "missing\n")
    expect("a skip is no pass", {"skips"}, 2)
    expect("and is not remembered", {"skips"}, 2)
    write("skips.txt", "fine\n")
    write("fails.txt", "bad\n")
    expect("a failure of its own", {"fails"}, 1)
    write("fails.txt", "fine\n")
    tool.chmod(0o644)
    expect("a tool that can't be run any more", ALL, 1)
    tool.chmod(0o755)
    expect("with it", ())
    (packages / "capstone").mkdir()
    expect("a Python package installed", ALL)
    Path(tmp, "home").chmod(0o755)
    expect("a cache open to others", (), 1)
    Path(tmp, "home").chmod(0o700)
    tool.write_text("#!/bin/sh\nexit 1\n")
    expect("a tool on PATH", ALL, 1)
    tool.write_text("#!/bin/sh\necho z >>'%s'\n" % (repo / "unrelated.txt"))
    expect("a file edited during the run", ALL, 1)

if problems:
    sys.exit("FAIL: " + "\nFAIL: ".join(problems))
print("==> check-memory: a pass ends with any change to what the check read")
