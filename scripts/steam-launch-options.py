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


def rewrite(text, token, ids):
    spellings = {token, legacy(token)}
    # Split on LF only, leaving each line's CR in place on CRLF files.
    lines = text.split("\n")
    done, in_apps, i = set(), False, 0
    while i < len(lines):
        line = lines[i].removesuffix("\r")
        i += 1
        if line.lower() == '\t\t\t\t"apps"':
            in_apps = True
        elif line == "\t\t\t\t}":
            in_apps = False
        match = re.fullmatch(r'\t{5}"(\d+)"', line)
        if not (in_apps and match and match[1] in ids and i < len(lines)
                and lines[i].removesuffix("\r") == "\t" * 5 + "{"):
            continue
        opening = lines[i]
        i += 1
        start = i
        while i < len(lines) and (lines[i].startswith("\t" * 6) or not lines[i].strip()):
            i += 1
        if i == len(lines) or lines[i].removesuffix("\r") != "\t" * 5 + "}":
            raise ValueError(f"Unclosed app block for {match[1]}")
        for k in range(start, i):
            key = re.match(r'\t{6}"LaunchOptions"', lines[k], re.IGNORECASE)
            if not key:
                continue
            opt = re.fullmatch(r'([ \t]+")((?:[^"\\\r]|\\[^\r])*)("[ \t]*(?://[^\r]*)?\r?)',
                               lines[k][key.end():])
            if not opt:
                raise ValueError(f"Invalid LaunchOptions for {match[1]}")
            val = opt[2]
            if not spellings & set(val.split()):
                rest = val if "%command%" in val else (val + " %command%").strip()
                lines[k] = f"{key[0]}{opt[1]}{token} {rest}{opt[3]}"
            break
        else:
            ending = "\r" if opening.endswith("\r") else ""
            lines.insert(i, f'\t\t\t\t\t\t"LaunchOptions"\t\t"{token} %command%"{ending}')
            i += 1
        done.add(match[1])
        i += 1
    return "\n".join(lines), done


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
