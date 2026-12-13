"""Exercise the macOS packager offline without touching the checkout or its Git state."""
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

repo = Path(__file__).resolve().parents[2]
script = Path("scripts/package-wine-patch-sources.sh")
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for path in [script, Path("NOTICE"), Path("LICENSE.wine"), Path("docs/WINECX.md")]:
        (root / path).parent.mkdir(exist_ok=True)
        shutil.copy(repo / path, root / path)
    for folder in [*repo.glob("*-patch"), repo / "winecx-gptk-patches"]:
        if folder.name != "fex-patch":
            shutil.copytree(folder, root / folder.name, symlinks=True,
                            ignore=shutil.ignore_patterns("__pycache__", "*.bin", "*.o"))
    (root / "scratch/wine-patch-sources-build/winecx.git").mkdir(parents=True)
    (root / "bin").mkdir()
    (root / "bin/git").write_text("""#!/bin/sh
case " $* " in
    *" --others "*) find *-patch* \\( -type f -o -type l \\) -print0 ;;
    *" ls-files "*) tr '\\n' '\\000' < tracked ;;
    *" cat-file "*) exit 0 ;;
    *" rev-parse "*) echo abcdef123456 ;;
    *" archive "*) tar -cf - LICENSE.wine ;;
    *" diff "*) exit 0 ;;
    *) exit 90 ;;
esac
""")
    (root / "bin/gh").write_text("#!/bin/sh\ntouch attempted-publish\nexit 99\n")
    for tool in (root / "bin").iterdir():
        tool.chmod(0o755)

    def run(*args, error=None):
        result = subprocess.run([str(script), *args], cwd=root, text=True,
                                env=dict(os.environ, PATH=f"{root}/bin:{os.environ['PATH']}"),
                                capture_output=True)
        if error:
            assert result.returncode and error in result.stderr, result
            return
        assert result.returncode == 0, result
        return root / "out" / result.stdout.split("archive: ")[1].splitlines()[0]

    tracked = "ntdll-patch/detour.c\nntdll-patch/AGENTS.md\n"
    (root / "tracked").write_text(tracked)
    (root / "winebus-patch/local.o").write_text("build output")
    check = root / "winebus-patch/test-hid.c"
    first = run()
    with tarfile.open(first) as archive:
        names = {name.split("/", 1)[1] for name in archive.getnames()}
        for path in root.glob("*-patch*/**/*"):
            if path.is_file() and (path.suffix in {".patch", ".py", ".sh", ".c"}
                                   or path.name == "README.md"):
                assert f"patches/{path.relative_to(root)}" in names, path
        assert "patches/winebus-patch/local.o" not in names
    check.write_text("changed check")
    second = run()
    assert second != first
    digest = second.read_bytes()
    (root / "tracked").write_text(tracked + "winebus-patch/test-hid.c\n")
    assert run() == second and second.read_bytes() == digest
    check.chmod(0o755)
    assert run() != second
    run("--publish", error="untracked")
    assert not (root / "attempted-publish").exists()
    (root / "tracked").write_text(tracked)
    check.unlink()
    run(error="test-hid.c")
    check.symlink_to(root / "NOTICE")
    run(error="test-hid.c")
    (root / "NOTICE").write_text((root / "NOTICE").read_text() + "\nwinebus-patch/omitted.patch\n")
    run(error="omitted.patch")
    print("Wine source packaging checks passed")
