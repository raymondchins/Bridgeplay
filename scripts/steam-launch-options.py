#!/usr/bin/env python3
"""Prepend a token to the Steam launch options of the given app IDs.

usage: steam-launch-options.py [--wait] <localconfig.vdf> <TOKEN> <appid...>
       steam-launch-options.py --resume [--wait] <localconfig.vdf>
       steam-launch-options.py --print <localconfig.vdf> <TOKEN> <appid...>

Steam loads localconfig.vdf when it starts, keeps it in memory, and writes the
whole file back every few minutes and when it quits. It takes no lock, so an
edit made while Steam runs is overwritten. The helper therefore writes only while
Steam is closed, and replaces the file atomically (a new file in the same
folder, then an atomic swap), so Steam reads either the old or the new file whole.
If the file swapped out is not the one read, Steam wrote in between: the swap is
undone and the edit starts over from Steam's copy.

The request is recorded beside the config before anything is written. If Steam
is running, or starts while the file is being replaced and may have loaded the
old version, the request stays recorded and the helper exits with status 3.
Any later run for the same config (or --resume) re-reads the file and applies
the request again if Steam dropped it. --wait waits for Steam to quit instead,
then checks and re-applies. A request is forgotten once the token is in the
file and Steam stayed closed throughout.

A token already present is left alone; an app with no launch options gets
"<TOKEN> %command%". A token is written with the public 3.0.0 spelling
(BRIDGEPLAY_*, ~/.bridgeplay/...) even when given as NOTPROTON_* or
~/.notproton/...; either spelling already in the launch options counts as present.

--print only reads the config and prints each app's suggested value.
"""
from contextlib import contextmanager
import ctypes
import errno
import fcntl
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time


DEFERRED = 3
WAIT_LIMIT = 30 * 60
POLL = 2
RECORD = ".bridgeplay-launch-options.{}.json"
LOCK = ".bridgeplay-launch-options.lock"


def public(t):
    return re.sub(r"\bNOTPROTON_", "BRIDGEPLAY_", t.replace("/.notproton/", "/.bridgeplay/"))


def legacy(t):
    return re.sub(r"\bBRIDGEPLAY_", "NOTPROTON_", t.replace("/.bridgeplay/", "/.notproton/"))


VDF_TOKEN = re.compile(r'\s+|//[^\r\n]*|"(?:[^"\\]|\\[\s\S])*"|[{}]|[^\s{}"]+|.')
APPS_PATH = ["userlocalconfigstore", "software", "valve", "steam", "apps"]
VALID_TOKEN = re.compile(r'(?:[^"\\\r\n\x00]|\\[^\r\n\x00])+')


class Deferred(Exception):
    pass


def parse(text, ids):
    """App blocks under UserLocalConfigStore/.../apps: id -> (end of "{", LaunchOptions match)."""
    stack, apps, key = [], {}, None
    for match in VDF_TOKEN.finditer(text, int(text.startswith("﻿"))):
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
            opening, option = apps[app]
            if option is not None or not raw.startswith('"'):
                raise ValueError(f"Invalid or duplicate LaunchOptions for {app}")
            apps[app] = (opening, match)
        elif raw == "{":
            stack.append(key)
            if stack[:-1] == APPS_PATH and key in ids:
                if key in apps:
                    raise ValueError(f"Duplicate app block for {key}")
                apps[key] = (match.end(), None)
        key = None
    if stack or key is not None:
        raise ValueError("Unclosed Steam config block or missing value.")
    return apps


def has_token(value, token):
    spellings = {token, legacy(token)}
    return re.search(r"(?<!\S)(?:" + "|".join(map(re.escape, spellings)) + r")(?!\S)", value) is not None


def suggested(value, token):
    if value is not None and has_token(value, token):
        return value
    # Without %command%, Steam appends the options to the game's command line.
    rest = (value or "") if "%command%" in (value or "") else ("%command% " + (value or "")).strip()
    return f"{token} {rest}"


def rewrite(text, token, ids):
    apps = parse(text, ids)
    edits = []
    for opening, option in apps.values():
        if option is None:
            end_of_line = text.find("\n", opening)
            eol = "\r\n" if end_of_line > 0 and text[end_of_line - 1] == "\r" else "\n"
            edits.append((opening, opening, f'{eol}\t\t\t\t\t\t"LaunchOptions"\t\t"{token} %command%"'))
        else:
            value = option[0][1:-1]
            if not has_token(value, token):
                edits.append((option.start() + 1, option.end() - 1, suggested(value, token)))
    for start, end, replacement in sorted(edits, reverse=True):
        text = text[:start] + replacement + text[end:]
    return text, set(apps)


def unescape(value):
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m[1], m[1]), value)


def launch_options(text, token, ids):
    # As typed into Steam's field: VDF escapes undone.
    return {app: suggested(unescape(option[0][1:-1]) if option else None, token)
            for app, (_, option) in parse(text, ids).items()}


def steam_running(owner):
    # Only this user's Steam loads and writes this user's config.
    result = subprocess.run(["/usr/bin/pgrep", "-x", "-U", str(owner), "steam_osx"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if result.returncode in (0, 1):
        return result.returncode == 0
    raise ValueError("Could not tell whether Steam is running.")


def wait_for_steam(owner, limit):
    deadline = time.monotonic() + limit
    while steam_running(owner):
        if time.monotonic() >= deadline:
            return False
        time.sleep(POLL)
    return True


def fsync_folder(folder):
    fd = os.open(folder, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


LIBC = ctypes.CDLL(None, use_errno=True)
COPYFILE_ACL_XATTR = 0x1 | 0x4


def write_beside(path, data, like=None, prefix=".bridgeplay-"):
    """A complete, synced file in path's folder, with like's mode, owner, ACL and xattrs."""
    folder = os.path.dirname(path)
    fd, temp = tempfile.mkstemp(dir=folder, prefix=prefix + os.path.basename(path) + ".")
    try:
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            if like is not None:
                info = os.fstat(like.fileno())
                if (info.st_uid, info.st_gid) != (os.getuid(), os.getgid()):
                    os.fchown(file.fileno(), info.st_uid, info.st_gid)
                if sys.platform == "darwin" and LIBC.fcopyfile(
                        like.fileno(), file.fileno(), None, COPYFILE_ACL_XATTR) != 0:
                    error = ctypes.get_errno()
                    raise OSError(error, os.strerror(error), path)
                os.fchmod(file.fileno(), stat.S_IMODE(info.st_mode))
            os.fsync(file.fileno())
    except BaseException:
        os.unlink(temp)
        raise
    return temp


RENAME_SWAP = 0x2  # renamex_np; RENAME_EXCHANGE has the same value for renameat2
AT_FDCWD = -100


def swap(a, b):
    """Atomically exchange two paths. False where the volume or system can't."""
    if hasattr(LIBC, "renamex_np"):
        result = LIBC.renamex_np(os.fsencode(a), os.fsencode(b), RENAME_SWAP)
    elif hasattr(LIBC, "renameat2"):
        result = LIBC.renameat2(AT_FDCWD, os.fsencode(a), AT_FDCWD, os.fsencode(b), RENAME_SWAP)
    else:
        return False
    if result == 0:
        return True
    error = ctypes.get_errno()
    if error in (errno.ENOTSUP, errno.EINVAL, errno.ENOSYS):
        return False
    raise OSError(error, os.strerror(error), b)


def version(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def helper_lock(folder):
    # Serializes runs of this helper. Steam ignores it.
    fd = os.open(os.path.join(folder, LOCK), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def record_path(path):
    return os.path.join(os.path.dirname(path), RECORD.format(os.path.basename(path)))


def load_record(path):
    name = os.path.basename(record_path(path))
    try:
        with open(record_path(path), encoding="utf-8") as file:
            record = json.load(file)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as error:
        raise ValueError(f"Could not read {name}: {error}") from error
    if not isinstance(record, dict) or not all(
            isinstance(k, str) and isinstance(v, list) and all(isinstance(i, str) for i in v)
            for k, v in record.items()):
        raise ValueError(f"{name} is not a launch options request.")
    return {token: set(ids) for token, ids in record.items()}


def save_record(config, record):
    path = record_path(config)
    record = {token: sorted(ids) for token, ids in record.items() if ids}
    if not record:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        return
    temp = write_beside(path, json.dumps(record, indent=1, sort_keys=True).encode() + b"\n")
    os.rename(temp, path)
    fsync_folder(os.path.dirname(path))


def backup(path, data, like):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    temp = write_beside(path, data, like)
    for n in range(1, 100):
        name = f"{path}.bridgeplay-{stamp}" + (f"-{n}" if n > 1 else "") + ".bak"
        try:
            os.link(temp, name)
        except FileExistsError:
            continue
        os.unlink(temp)
        return name
    os.unlink(temp)
    raise OSError(f"Could not name a backup beside {path}")


def apply(path, record, owner):
    """Write every recorded token while Steam is closed. Returns (found ids, backup or None)."""
    for _ in range(5):
        if steam_running(owner):
            raise Deferred("Steam is running and would overwrite the edit.")
        with open(path, "rb") as live:
            read = os.fstat(live.fileno())
            before = live.read()
            text = before.decode("utf-8")
            found = set()
            for token, ids in sorted(record.items()):
                text, done = rewrite(text, token, ids)
                found |= done
            after = text.encode("utf-8")
            if after == before:
                return found, None
            saved = backup(path, before, live)
            staged = write_beside(path, after, live)
        written = None

        def ours():
            # Our staged file, unchanged: anything else may be Steam's newer copy, so it stays.
            with open(staged, "rb") as f:
                return os.fstat(f.fileno()).st_ino == written and f.read() == after

        try:
            if steam_running(owner):
                os.unlink(staged)
                os.unlink(saved)
                raise Deferred("Steam is running and would overwrite the edit.")
            # After that check, so a Steam that wrote as it quit is seen: start over from
            # whatever changed the file since the read.
            if version(os.stat(path)) != version(read):
                os.unlink(staged)
                os.unlink(saved)
                continue
            written = os.stat(staged).st_ino
            if swap(staged, path):
                # staged now holds what was live. Steam may have started, written and quit
                # since the check above: put its copy back and start over from it.
                with open(staged, "rb") as gone:
                    kept = os.fstat(gone.fileno()).st_ino == read.st_ino and gone.read() == before
                if not kept:
                    changing = f"The config kept changing during the edit. The other copy is at {staged}."
                    try:
                        back = swap(staged, path)
                    except OSError as error:
                        raise ValueError(f"{changing} ({error})") from error
                    if not back or not ours():
                        raise ValueError(changing)
                    os.unlink(staged)
                    os.unlink(saved)
                    continue
                os.unlink(staged)
            else:
                # CEILING: no atomic swap on this volume, so a Steam that writes between the
                # check above and this rename loses that write — swap support covers APFS/HFS+.
                os.rename(staged, path)
        except BaseException:
            # After a swap, staged may hold Steam's copy: only our own file is removed.
            if os.path.lexists(staged) and (written is None or ours()):
                os.unlink(staged)
            raise
        fsync_folder(os.path.dirname(path))
        # Steam that started around the rename may have loaded the old file and will write
        # it back. Only a check after it quits can tell.
        if steam_running(owner):
            raise Deferred(f"Steam started during the edit and may keep the old options. Backup at {saved}.")
        # A Steam that started before the rename and quit before that check wrote back what
        # it loaded. Anything but our file means start over from what is there now.
        with open(path, "rb") as live:
            if os.fstat(live.fileno()).st_ino == written and live.read() == after:
                return found, saved
    raise ValueError("The config kept changing. Run the command again.")


def run(path, request, wait):
    path = os.path.realpath(path)
    folder = os.path.dirname(path)
    owner = os.stat(path).st_uid
    with helper_lock(folder):
        record = load_record(path)
        for token, ids in request.items():
            record.setdefault(token, set()).update(ids)
        for token in record:
            if not VALID_TOKEN.fullmatch(token):
                raise ValueError("Expected a one-line launch token with quotes and backslashes VDF-escaped.")
        save_record(path, record)
        backups = []
        deadline = time.monotonic() + WAIT_LIMIT
        while True:
            try:
                found, saved = apply(path, record, owner)
            except Deferred:
                if not wait:
                    raise
                if not wait_for_steam(owner, max(0, deadline - time.monotonic())):
                    raise
                continue
            if saved:
                backups.append(saved)
            # Satisfied while Steam stayed closed: nothing left to check.
            save_record(path, {})
            return found, backups, set().union(*record.values())


def main(argv):
    args = list(argv)
    mode = {"--resume", "--print"} & set(args[:2])
    wait = "--wait" in args[:2]
    args = [a for a in args[:2] if a not in ("--resume", "--print", "--wait")] + args[2:]
    resume, printing = "--resume" in mode, "--print" in mode
    if (resume and len(args) != 1) or (not resume and len(args) < 3) or (printing and wait):
        sys.exit(__doc__.split("\n\n")[1])
    path = args[0]
    if not resume:
        token, ids = public(args[1]), set(args[2:])
        # Printed values are pasted into Steam's field as they are; written ones are VDF-escaped.
        shape = re.compile(r"[^\r\n\x00]+") if printing else VALID_TOKEN
        if not ids or not all(i.isdigit() for i in ids) or not shape.fullmatch(token):
            sys.exit("Expected app IDs and a one-line token with quotes and backslashes VDF-escaped.")
    if printing:
        with open(path, encoding="utf-8") as file:
            values = launch_options(file.read(), token, ids)
        for app in sorted(values, key=int):
            print(f"{app}\t{values[app]}")
        if ids - set(values):
            print("App IDs missing from this config:", " ".join(sorted(ids - set(values), key=int)),
                  file=sys.stderr)
        return 0
    try:
        found, backups, asked = run(path, {} if resume else {token: ids}, wait)
    except Deferred as why:
        print(f"{why} The request is recorded. Quit Steam, then run this again or use --resume.",
              file=sys.stderr)
        return DEFERRED
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    print("updated" if backups else "nothing to change", sorted(found), "missing", sorted(asked - found))
    for saved in backups:
        print("backup at", saved)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
