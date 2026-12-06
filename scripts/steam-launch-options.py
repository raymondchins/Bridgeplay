#!/usr/bin/env python3
"""Print launch-option values for pasting into Steam.

usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>

Pass the token as it should appear in Steam, with shell quoting as needed.
Reads localconfig.vdf and prints one suggested value per matched app ID.
Set the value in the game's Properties in Steam after checking its current
launch options. Legacy Bridgeplay prefixes count as already present.
"""

from pathlib import Path
import re
import sys


def public(t):
    return re.sub(r"\bNOTPROTON_", "BRIDGEPLAY_", t.replace("/.notproton/", "/.bridgeplay/"))


def legacy(t):
    return re.sub(r"\bBRIDGEPLAY_", "NOTPROTON_", t.replace("/.bridgeplay/", "/.notproton/"))


VDF_TOKEN = re.compile(r'\s+|//[^\r\n]*|"(?:[^"\\]|\\[\s\S])*"|[{}]|[^\s{}"]+|.')
APPS_PATH = ["userlocalconfigstore", "software", "valve", "steam", "apps"]


def launch_options(text, token, ids):
    spellings = re.compile(r"(?<!\S)(?:" + "|".join(map(re.escape, {token, legacy(token)})) + r")(?!\S)")
    stack, apps, key = [], {}, None
    for match in VDF_TOKEN.finditer(text, int(text.startswith("\ufeff"))):
        raw = match[0]
        if raw.isspace() or raw.startswith("//"):
            continue
        if key is None:
            if raw == "}" and stack:
                stack.pop()
            elif raw in ('{', '}', '"'):
                raise ValueError("Malformed Steam config.")
            else:
                key = (raw[1:-1] if raw.startswith('"') else raw).lower()
            continue

        if raw in ('}', '"'):
            raise ValueError("Malformed Steam config.")
        if key == "launchoptions" and stack[:-1] == APPS_PATH and stack[-1] in apps:
            app = stack[-1]
            option = apps[app]
            if option is not None or not raw.startswith('"'):
                raise ValueError(f"Invalid or duplicate LaunchOptions for {app}")
            apps[app] = match[0][1:-1]
        elif raw == "{":
            stack.append(key)
            if stack[:-1] == APPS_PATH and key in ids:
                if key in apps:
                    raise ValueError(f"Duplicate app block for {key}")
                apps[key] = None
        key = None
    if stack or key is not None:
        raise ValueError("Unclosed Steam config block or missing value.")

    suggestions = {}
    for app, raw in apps.items():
        # Steam's UI expects the value without the VDF string escaping.
        value = re.sub(r'\\(["\\])', r'\1', raw or "")
        if any(char in value for char in "\r\n\x00"):
            raise ValueError(f"LaunchOptions for {app} contains a line break or NUL.")
        if not spellings.search(value):
            rest = value if "%command%" in value else (value + " %command%").strip()
            value = f"{token} {rest}"
        suggestions[app] = value
    return suggestions


def main():
    if len(sys.argv) < 4:
        sys.exit("usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>")
    path, token, *app_ids = sys.argv[1:]
    ids = set(app_ids)
    if not token.strip() or any(char in token for char in "\r\n\x00"):
        sys.exit("Expected a nonempty launch token on one line.")
    if any(not re.fullmatch(r"[0-9]+", app) for app in ids):
        sys.exit("Expected numeric Steam app IDs.")
    try:
        suggestions = launch_options(Path(path).read_bytes().decode("utf-8"), public(token), ids)
    except (OSError, ValueError) as error:
        sys.exit(str(error))
    for app, value in sorted(suggestions.items(), key=lambda item: int(item[0])):
        print(f"{app}\t{value}")
    if missing := ids - suggestions.keys():
        print("App IDs missing from this config: " + ", ".join(sorted(missing, key=int)), file=sys.stderr)


if __name__ == "__main__":
    main()
