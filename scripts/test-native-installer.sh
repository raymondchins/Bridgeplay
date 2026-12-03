#!/bin/sh
set -eu

if [ "$(uname -s)" != "Darwin" ]; then
    echo "This smoke test requires macOS." >&2
    exit 2
fi

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/bridgeplay-installer.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT HUP INT TERM

xcrun --find swiftc >/dev/null
xcrun swiftc -swift-version 6 \
    "$repo_root"/app/Sources/BridgeplayInstallerCore/*.swift \
    "$repo_root"/installer/tests/native-installer-core-smoke.swift \
    -o "$work_dir/native-installer-core-smoke"

xcrun clang -Wall -Wextra -Werror -dynamiclib "$repo_root/installer/tests/kill-swap.c" -o "$work_dir/kill-swap.dylib"
xcrun clang -Wall -Wextra -Werror "$repo_root/installer/replace-tree.c" -o "$work_dir/replace-tree"
sed -n '/^replace_tree() {/,/^# Valve/{ /^# Valve/!p; }' "$repo_root/installer/Install.command" > "$work_dir/shell-replacement.sh"
BRIDGEPLAY_TEST_SWAP_HOOK="$work_dir/kill-swap.dylib" "$work_dir/native-installer-core-smoke" "$work_dir/fixtures"
CFFIXED_USER_HOME="$work_dir" python3 "$repo_root/installer/tests/download-server.py" \
    "$work_dir/native-installer-core-smoke" "$work_dir/downloads"

python3 - "$repo_root" <<'PY'
import json
from pathlib import Path
import re
import sys

sources = Path(sys.argv[1]) / "app/Sources"
shell = (Path(sys.argv[1]) / "installer/Install.command").read_text()
service = (sources / "BridgeplayInstallerCore/InstallerService.swift").read_text()
assert re.search(r"^app_requirement='(.*)'$", shell, re.M)[1] == re.search(
    r'(?m)releaseSigningRequirement = #"(.*)"#$', service
)[1], "Shell and native recovery must trust the same release signers"
installer = sources / "BridgeplayInstaller"
view = (installer / "InstallerView.swift").read_text()
catalog = json.loads((installer / "Resources/Localization/Localizable.xcstrings").read_text())
strings = catalog["strings"]


def translation(key, locale):
    return strings[key]["localizations"][locale]["stringUnit"]["value"]


assert translation("Bridgeplay Installer", "zh-Hans") == "Bridgeplay 安装器"

detail = view.split("private var detail:", 1)[1].split("private var rail:", 1)[0]
installing = detail.split("case .installing:", 1)[1].split("case .done:", 1)[0]
messages = re.findall(r'tr\("([^"]+)"\)', installing)
assert len(messages) == 2, "Expected progress copy for setup and app replacement"
for message in messages:
    assert message.endswith("Keep the installer open.") and "Please" not in message, message
    for locale, instruction in (
        ("it", ". Lascia aperto il programma di installazione."),
        ("ru", ". Оставьте установщик открытым."),
        ("zh-Hans", "。安装期间需保持安装器打开。"),
    ):
        assert translation(message, locale).endswith(instruction), (message, locale)

# Check the SwiftUI modifiers on the images so adjacent text stays accessible.
assert re.search(r'Image\(systemName: "exclamationmark\.circle"\)\s*'
                 r'\.foregroundStyle\(BP\.red\)\s*\.accessibilityHidden\(true\)', view)
assert re.search(r'Image\(systemName: icon\)[^\n]*\s*\.accessibilityHidden\(true\)', view)
# Both installer rail marks inherit their accessibility from the shared view.
theme = (sources / "BridgeplayUI/BridgeplayTheme.swift").read_text()
mark = theme.split("public struct BridgeplayMark:", 1)[1].split("public struct GlassMark:", 1)[0]
assert ".accessibilityHidden(true)" in mark
print("Installer UI regression checks passed.")
PY
