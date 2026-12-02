#!/usr/bin/env python3
"""Prepend a token to the Steam launch options of the given app IDs.

usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>

Edits userdata/<id>/config/localconfig.vdf in place. Run it only while Steam
is fully closed (Steam rewrites the file on exit). Writes keep a backup beside
the original. A token already present is left alone; an app with no launch
options gets "<TOKEN> %command%".

A token is written with the public 3.0.0 spelling (BRIDGEPLAY_*, ~/.bridgeplay/...)
even when given as NOTPROTON_* or ~/.notproton/...; either spelling already in the
launch options counts as present.
"""
import fcntl
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile


def public(t):
    return re.sub(r"\bNOTPROTON_", "BRIDGEPLAY_", t.replace("/.notproton/", "/.bridgeplay/"))


def legacy(t):
    return re.sub(r"\bBRIDGEPLAY_", "NOTPROTON_", t.replace("/.bridgeplay/", "/.notproton/"))


VDF_TOKEN = re.compile(r'\s+|//[^\r\n]*|"(?:[^"\\\r\n]|\\[^\r\n])*"|[{}]|[^\s{}"]+|.')
APPS_PATH = ["software", "valve", "steam", "apps"]


def rewrite(text, token, ids):
    spellings = {token, legacy(token)}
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
        if key == "launchoptions" and len(stack) == 6 and stack[1:5] == APPS_PATH and stack[-1] in apps:
            app = stack[-1]
            opening, option = apps[app]
            if option is not None or not raw.startswith('"'):
                raise ValueError(f"Invalid or duplicate LaunchOptions for {app}")
            apps[app] = (opening, match)
        elif raw == "{":
            stack.append(key)
            if len(stack) == 6 and stack[1:5] == APPS_PATH and key in ids:
                if key in apps:
                    raise ValueError(f"Duplicate app block for {key}")
                apps[key] = (match.end(), None)
        key = None
    if stack or key is not None:
        raise ValueError("Unclosed Steam config block or missing value.")

    edits = []
    for opening, option in apps.values():
        if option is None:
            end_of_line = text.find("\n", opening)
            eol = "\r\n" if end_of_line > 0 and text[end_of_line - 1] == "\r" else "\n"
            edits.append((opening, opening, f'{eol}\t\t\t\t\t\t"LaunchOptions"\t\t"{token} %command%"'))
        else:
            val = option[0][1:-1]
            if not spellings & set(val.split()):
                rest = val if "%command%" in val else (val + " %command%").strip()
                edits.append((option.start() + 1, option.end() - 1, f"{token} {rest}"))
    for start, end, replacement in sorted(edits, reverse=True):
        text = text[:start] + replacement + text[end:]
    return text, set(apps)


def require_steam_closed():
    result = subprocess.run(["/usr/bin/pgrep", "-x", "steam_osx"], stdout=subprocess.DEVNULL)
    if result.returncode == 0:
        raise ValueError("Quit Steam first. It rewrites localconfig.vdf on exit.")
    if result.returncode != 1:
        raise ValueError("Could not determine whether Steam is running.")


def snapshot(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def stage(path, prefix, data, info):
    with tempfile.NamedTemporaryFile(dir=os.path.dirname(path), prefix=prefix, delete=False) as file:
        try:
            file.write(data)
            file.flush()
            staged = os.fstat(file.fileno())
            if (staged.st_uid, staged.st_gid) != (info.st_uid, info.st_gid):
                os.fchown(file.fileno(), info.st_uid, info.st_gid)
            os.fchmod(file.fileno(), stat.S_IMODE(info.st_mode))
            os.fsync(file.fileno())
        except BaseException:
            os.unlink(file.name)
            raise
        return file.name


def update(path, token, ids):
    path = os.path.realpath(path)
    if not re.fullmatch(r'(?:[^"\\\r\n\x00]|\\[^\r\n\x00])+', token):
        raise ValueError("Expected a nonempty launch token with any quotes and backslashes VDF-escaped.")
    with open(path, "rb") as original:
        fcntl.flock(original, fcntl.LOCK_EX)
        info = os.fstat(original.fileno())
        before = original.read()
        after, done = rewrite(before.decode("utf-8"), token, ids)
        after = after.encode("utf-8")
        if before == after:
            return done, None

        require_steam_closed()
        staged = stage(path, ".localconfig.", after, info)
        try:
            backup = stage(path, os.path.basename(path) + ".bak-bridgeplay-", before, info)
            require_steam_closed()
            if snapshot(info) != snapshot(os.stat(path)):
                raise ValueError("The config changed during the edit. Run the command again.")
            os.replace(staged, path)
        finally:
            Path(staged).unlink(missing_ok=True)
    return done, backup


def main():
    if len(sys.argv) < 4:
        sys.exit("usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>")
    path, token = sys.argv[1], public(sys.argv[2])
    ids = set(sys.argv[3:])
    try:
        done, backup = update(path, token, ids)
    except (OSError, ValueError) as error:
        sys.exit(str(error))
    if backup:
        print("updated", sorted(done), "missing", sorted(ids - done))
        print("backup at", backup)
    else:
        print("nothing to change", "missing", sorted(ids - done))


if __name__ == "__main__":
    main()
