#!/bin/bash
# Pack the Corresponding Source (LGPL-2.1-or-later) of the patched WineCX binaries listed
# in NOTICE under "Patched Wine (WineCX) binaries": a full source tree of winecx at each
# pinned commit, plus every patch directory in this repository and the recipe docs, into
# out/wine-patch-sources-<id>.tar.gz. The id is derived from the pinned commits and the
# patch files, so it only changes when one of those does.
#
#   scripts/package-wine-patch-sources.sh            pack local sources, including untracked fixes
#   scripts/package-wine-patch-sources.sh --publish  require committed sources before publishing
#
# The source for these binaries is winecx (https://github.com/dappermint/winecx) at the
# exact commits patched, plus the patches here. LGPL-2.1-or-later asks whoever distributes
# the binaries to also provide that source, so Bridgeplay publishes it alongside its own
# releases, crediting winecx as the source. Run it again whenever docs/WINECX.md's winecx
# pins change, then run with --publish and update NOTICE's pin.
set -euo pipefail

die() { echo "==> $*" >&2; exit 1; }

repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
publish=0
case "${1:-}" in
	--publish) publish=1 ;;
	"") ;;
	*) die "usage: $0 [--publish]" ;;
esac

# Keep this list in step with the "Patched Wine (WineCX) binaries" section of NOTICE.
patch_dirs="winecx-gptk-patches win32u-patch winemac-patch winebus-patch winecoreaudio-patch mfreadwrite-patch winegstreamer-patch mmdevapi-patch wined3d-patch ws2_32-patch d3dx11-patch d3dx9-patch ngx-signer-patch hide-wine-exports-patch ntdll-patch"
for d in $patch_dirs; do
	[ -d "$d" ] || die "missing $d; update patch_dirs in $0 to match NOTICE"
done

winecx_url=https://github.com/dappermint/winecx.git
sha_1123=$(sed -n 's/^  WineCX 11\.23 (winecx \([0-9a-f]\{40\}\), runtime.*/\1/p' NOTICE)
sha_1117=$(sed -n 's/^  WineCX 11\.17 (winecx \([0-9a-f]\{40\}\), runtime.*/\1/p' NOTICE)
sha_1115=$(sed -n 's/^  WineCX 11\.15 (winecx \([0-9a-f]\{40\}\), runtime.*/\1/p' NOTICE)
[ -n "$sha_1123" ] && [ -n "$sha_1117" ] && [ -n "$sha_1115" ] || die "could not read the winecx pins from NOTICE"
# docs/WINECX.md holds the pins the binaries are built from, so NOTICE must agree with it.
for sha in "$sha_1123" "$sha_1117" "$sha_1115"; do
	grep -qF "winecx \`$sha\`" docs/WINECX.md || die "winecx $sha in NOTICE is not pinned in docs/WINECX.md"
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Take one snapshot for both the id and the archive. Local builds can precede git add.
id=$(python3 - "$work/stage" "$publish" "$sha_1123" "$sha_1117" "$sha_1115" "$patch_dirs" <<'PY'
import hashlib
from pathlib import Path
import re
import subprocess
import sys

stage = Path(sys.argv[1])
dirs = sys.argv[6].split()

def listing(*options):
    raw = subprocess.check_output(["git", "ls-files", "-z", *options, "--", *dirs])
    return set(raw.decode().split("\0")) - {""}

tracked = listing()
files = tracked | {name for name in listing("--others", "--exclude-standard")
                   if Path(name).suffix in {".patch", ".py", ".sh", ".c", ".h", ".S", ".ld"}
                   or Path(name).name == "README.md"}

required = {
    "winebus-patch/README.md", "winecoreaudio-patch/README.md", "winecx-gptk-patches/README.md",
    "winebus-patch/test-hid.c", "winebus-patch/winecx-11.17-hid-report-length.patch",
    "winecoreaudio-patch/check-event-timer.py", "winecoreaudio-patch/winecx-11.23-event-timer.patch",
    "ntdll-patch/runtime-1117/build.sh", "ntdll-patch/runtime-1117/check.py",
    "mfreadwrite-patch/README.md", "mfreadwrite-patch/check.sh",
    "mfreadwrite-patch/winecx-11.17-shared-output.patch",
}
for doc in ("NOTICE", "docs/WINECX.md"):
    required.update(re.findall(r"\b[\w-]+-patch(?:es)?/[\w./-]+\.(?:patch|py|sh|c|md)\b",
                               Path(doc).read_text()))
for n in (1, 2, 3, 5, 6, 7, 8):
    prefix = f"winecx-gptk-patches/{n:04}-"
    if not any(name.startswith(prefix) and name.endswith(".patch") for name in files):
        sys.exit(f"missing {prefix}*.patch")
# The ARM64 engine ships its own corresponding source archive.
files = {name for name in files if "/arm64/" not in name}
required = {name for name in required if "/arm64/" not in name}
if required - files:
    sys.exit("missing source: " + ", ".join(sorted(required - files)))
if sys.argv[2] == "1":
    if files - tracked:
        sys.exit("untracked source: " + ", ".join(sorted(files - tracked)))
    subprocess.run(["git", "diff", "--exit-code", "--stat", "HEAD", "--", *dirs,
                    "docs/WINECX.md", "LICENSE.wine", "scripts/package-wine-patch-sources.sh"],
                   check=True)

digest = hashlib.sha256("\n".join(sys.argv[3:6]).encode())
for name in sorted(files | {"docs/WINECX.md", "LICENSE.wine", "scripts/package-wine-patch-sources.sh"}):
    source = Path(name)
    if ("\n" in name or not source.is_file() or source.resolve() != source.absolute()
            or not source.stat().st_size):
        sys.exit(f"missing, empty or linked source: {name}")
    data = source.read_bytes()
    mode = 0o755 if name in files and source.stat().st_mode & 0o100 else 0o644
    digest.update(f"{name}\0{mode}\0".encode() + hashlib.sha256(data).digest())
    if name != "scripts/package-wine-patch-sources.sh":
        dest = stage / "patches" / name if name in files else stage / source.name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        dest.chmod(mode)
print(digest.hexdigest()[:12])
PY
)
name=wine-patch-sources-$id
stage="$work/$name"
mv "$work/stage" "$stage"
mirror="$repo/scratch/wine-patch-sources-build/winecx.git"
mkdir -p "$(dirname "$mirror")"
if [ ! -d "$mirror" ]; then
	echo "==> cloning winecx (bare, shared by every pin)"
	git clone --quiet --bare "$winecx_url" "$mirror"
fi
for sha in "$sha_1123" "$sha_1117" "$sha_1115"; do
	git -C "$mirror" cat-file -e "$sha^{commit}" 2>/dev/null \
		|| git -C "$mirror" fetch --quiet origin "$sha"
	git -C "$mirror" cat-file -e "$sha^{commit}" 2>/dev/null || die "winecx $sha not found"
done

extract() {
	short=$(git -C "$mirror" rev-parse --short=12 "$1")
	dest="$stage/winecx-$2-$short"
	mkdir -p "$dest"
	# tar.umask defaults to the archiving user's git config (0002, or their umask if set to
	# "user"), so without pinning it here the modes git archive writes, and so what the
	# chmod pass below normalizes them to, would depend on whoever runs this script.
	# core.attributesFile defaults to a path under the user's home directory; export-ignore
	# or export-subst rules there would change which files or bytes come out of this archive
	# without changing winecx's pinned commit, so point it at nothing instead.
	git -c tar.umask=0022 -c core.attributesFile=/dev/null \
		-C "$mirror" archive --format=tar "$1" | tar -x -C "$dest"
}
extract "$sha_1123" 11.23
extract "$sha_1117" 11.17
extract "$sha_1115" 11.15

cat >"$stage/README.md" <<EOF
# WineCX patch sources

The LGPL-2.1-or-later Corresponding Source for the patched Wine (WineCX) binaries that
NOTICE lists under "Patched Wine (WineCX) binaries" ($id):

- \`winecx-11.23-$(git -C "$mirror" rev-parse --short=12 "$sha_1123")/\`,
  \`winecx-11.17-$(git -C "$mirror" rev-parse --short=12 "$sha_1117")/\` and
  \`winecx-11.15-$(git -C "$mirror" rev-parse --short=12 "$sha_1115")/\`: the unmodified
  winecx source at the commit each binary is built from (dappermint/winecx,
  $winecx_url).
- \`patches/winecx-gptk-patches/\`: the patches dappermint/winecx-gptk applies to winecx
  before building runtime 4.9.0, which the 11.23 binaries are built after (their authors
  are in each file).
- \`patches/\`: this repository's patches and build recipes, one directory per binary,
  copied as of this archive.
- \`WINECX.md\`: how Bridgeplay lays the binaries over the engine and the per-binary build
  recipes; \`LICENSE.wine\`: Wine's license notice and the LGPL-2.1 text. The full list
  mapping each shipped file to its source commit and patch is NOTICE, in the Bridgeplay
  repository (https://github.com/raymondchins/Bridgeplay/blob/main/NOTICE).

Built by \`scripts/package-wine-patch-sources.sh\`.
EOF

# Keep each file's executable bit: winecx's configure and its own build scripts need it
# to match the "Rebuilding" recipes in docs/WINECX.md and each patch's README.
find "$stage" -type d -exec chmod 755 {} +
find "$stage" -type f -perm -u+x -exec chmod 755 {} +
find "$stage" -type f ! -perm -u+x -exec chmod 644 {} +
find "$stage" -exec env TZ=UTC touch -h -t 202601010000 {} +
(cd "$work" && find "$name" -type f | LC_ALL=C sort) >"$work/list"
mkdir -p out
archive=out/$name.tar.gz
(cd "$work" && COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel --no-xattrs \
	--no-mac-metadata -cf - -T "$work/list") | gzip -n -9 >"$archive"
sha=$(shasum -a 256 "$archive" | cut -d' ' -f1)
echo "==> $archive ($(du -h "$archive" | cut -f1 | tr -d ' ')), sha256 $sha"

echo "==> pin for NOTICE (Patched Wine (WineCX) binaries):"
echo "    archive: $name.tar.gz"
echo "    sha256: $sha"
echo "    release tag: $name"

[ "$publish" -eq 1 ] || exit 0
slug=raymondchins/Bridgeplay
if gh release view "$name" -R "$slug" >/dev/null 2>&1; then
	assets=$(gh release view "$name" -R "$slug" --json assets -q '.assets[].name')
	if grep -qxF "$name.tar.gz" <<<"$assets"; then
		echo "==> $name is already published"
	else
		# A release left without its asset by a failed upload.
		gh release upload "$name" "$archive" -R "$slug"
		echo "==> uploaded $name.tar.gz to https://github.com/$slug/releases/tag/$name"
	fi
	exit 0
fi
gh release create "$name" "$archive" -R "$slug" --prerelease --latest=false \
	--title "WineCX patch sources ($id)" \
	--notes "The LGPL-2.1-or-later Corresponding Source for the patched Wine (WineCX) binaries in NOTICE: winecx at the pinned commits plus this repository's patches and build recipes. Built by scripts/package-wine-patch-sources.sh."
echo "==> published https://github.com/$slug/releases/tag/$name"
