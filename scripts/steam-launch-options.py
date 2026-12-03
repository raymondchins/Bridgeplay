#!/usr/bin/env python3
"""Prepend a token to the Steam launch options of the given app IDs.

usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>

Edits userdata/<id>/config/localconfig.vdf in place. Run it only while Steam
is fully closed (Steam rewrites the file on exit). Writes keep an independent
backup and the displaced file beside the config to preserve concurrent writes.
If Steam starts during the exchange, the helper reports an error and keeps
the recovery copies without swapping the live file again. Steam may already
have read the complete edit and can write it back on exit.
If the live config changes during the last Steam process check, the helper
leaves it in place and reports the location of the unpublished edit.
An existing token is left alone.
An app with no launch options gets "<TOKEN> %command%".

A token is written with the public 3.0.0 spelling (BRIDGEPLAY_*, ~/.bridgeplay/...)
even when given as NOTPROTON_* or ~/.notproton/...; either spelling already in the
launch options counts as present.
"""
from contextlib import contextmanager
import ctypes
import errno
import fcntl
import os
import re
import stat
import subprocess
import sys
import tempfile


LIBC = ctypes.CDLL(None, use_errno=True)
COPYFILE_METADATA = 0x7  # ACL, stat, extended attributes
ACL_TYPE_EXTENDED = 0x100
RENAME_SWAP = 0x2
RENAME_EXCL = 0x4


def public(t):
    return re.sub(r"\bNOTPROTON_", "BRIDGEPLAY_", t.replace("/.notproton/", "/.bridgeplay/"))


def legacy(t):
    return re.sub(r"\bBRIDGEPLAY_", "NOTPROTON_", t.replace("/.bridgeplay/", "/.notproton/"))


VDF_TOKEN = re.compile(r'\s+|//[^\r\n]*|"(?:[^"\\]|\\[\s\S])*"|[{}]|[^\s{}"]+|.')
APPS_PATH = ["userlocalconfigstore", "software", "valve", "steam", "apps"]


def rewrite(text, token, ids):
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

    edits = []
    for opening, option in apps.values():
        if option is None:
            end_of_line = text.find("\n", opening)
            eol = "\r\n" if end_of_line > 0 and text[end_of_line - 1] == "\r" else "\n"
            edits.append((opening, opening, f'{eol}\t\t\t\t\t\t"LaunchOptions"\t\t"{token} %command%"'))
        else:
            val = option[0][1:-1]
            if not spellings.search(val):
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
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns,
            info.st_mode, info.st_uid, info.st_gid, info.st_flags)


def read_attribute_bytes(read):
    size = read(None, 0)
    if size == 0:
        return b""
    if size > 0:
        buffer = ctypes.create_string_buffer(size)
        count = read(buffer, size)
        if count >= 0:
            return buffer.raw[:count]
    error = ctypes.get_errno()
    raise OSError(error, os.strerror(error))


def security_metadata(file):
    fd = file.fileno()
    LIBC.flistxattr.restype = ctypes.c_ssize_t
    LIBC.fgetxattr.restype = ctypes.c_ssize_t
    names = read_attribute_bytes(lambda buf, size: LIBC.flistxattr(fd, buf, size, 0))
    attributes = {
        name: read_attribute_bytes(lambda buf, size: LIBC.fgetxattr(fd, name, buf, size, 0, 0))
        for name in names.split(b"\0") if name
    }
    LIBC.acl_get_fd_np.restype = ctypes.c_void_p
    LIBC.acl_to_text.restype = ctypes.c_void_p
    acl = LIBC.acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
    if not acl:
        error = ctypes.get_errno()
        if error in (errno.ENOENT, errno.ENOTSUP):
            return attributes, None
        raise OSError(error, os.strerror(error))
    try:
        text = LIBC.acl_to_text(ctypes.c_void_p(acl), None)
        if not text:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        try:
            return attributes, ctypes.string_at(text)
        finally:
            LIBC.acl_free(ctypes.c_void_p(text))
    finally:
        LIBC.acl_free(ctypes.c_void_p(acl))


def stage(path, original, data, info, marker):
    prefix = os.path.basename(path) + marker
    with tempfile.NamedTemporaryFile(dir=os.path.dirname(path), prefix=prefix, delete=False) as file:
        try:
            file.write(data)
            file.flush()
            staged = os.fstat(file.fileno())
            if (staged.st_uid, staged.st_gid) != (info.st_uid, info.st_gid):
                os.fchown(file.fileno(), info.st_uid, info.st_gid)
            if LIBC.fcopyfile(original.fileno(), file.fileno(), None, COPYFILE_METADATA) != 0:
                error = ctypes.get_errno()
                raise OSError(error, os.strerror(error), path)
            os.fchmod(file.fileno(), stat.S_IMODE(info.st_mode))
            os.fsync(file.fileno())
        except BaseException:
            os.unlink(file.name)
            raise
        return file.name


def rename_with_flags(source, path, flags):
    if LIBC.renamex_np(os.fsencode(source), os.fsencode(path), flags) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), path)


def exchange(staged, path):
    rename_with_flags(staged, path, RENAME_SWAP)


def publish_backup(path, original, data, info):
    parent = os.path.dirname(path)
    with tempfile.TemporaryDirectory(dir=parent, prefix=".bridgeplay-backup-") as directory:
        temp = stage(os.path.join(directory, os.path.basename(path)), original, data, info, ".bak-bridgeplay-")
        backup = os.path.join(parent, os.path.basename(temp))
        rename_with_flags(temp, backup, RENAME_EXCL)
    return backup


def config_version(path):
    with open(path, "rb") as handle:
        return snapshot(os.fstat(handle.fileno())), security_metadata(handle), handle.read()


def version(stat_info):
    return snapshot(stat_info), stat_info.st_ctime_ns


def still_current(path, info, data):
    expected = version(info)
    try:
        with open(path, "rb") as live:
            return (version(os.fstat(live.fileno())) == expected and live.read() == data
                    and version(os.stat(path)) == expected)
    except OSError:
        return False


@contextmanager
def lock_live_config(path):
    for _ in range(3):
        with open(path, "rb") as original:
            fcntl.flock(original, fcntl.LOCK_EX)
            if os.path.samestat(os.fstat(original.fileno()), os.stat(path)):
                yield original
                return
    raise ValueError("The config kept changing before it could be locked. Run the command again.")


def update(path, token, ids):
    path = os.path.realpath(path)
    if not re.fullmatch(r'(?:[^"\\\r\n\x00]|\\[^\r\n\x00])+', token):
        raise ValueError("Expected a nonempty launch token with any quotes and backslashes VDF-escaped.")
    with lock_live_config(path) as original:
        info = os.fstat(original.fileno())
        before = original.read()
        after, done = rewrite(before.decode("utf-8"), token, ids)
        after = after.encode("utf-8")
        if before == after:
            return done, None

        require_steam_closed()
        metadata = security_metadata(original)
        staged = stage(path, original, after, info, ".displaced-bridgeplay-")
        backup = None
        try:
            replacement = open(staged, "rb")
        except OSError:
            os.unlink(staged)
            raise
        with replacement:
            published = snapshot(os.fstat(replacement.fileno()))
            preserve_edit = False
            try:
                fcntl.flock(replacement, fcntl.LOCK_EX)
                # A writer can still hold the original inode after the exchange.
                backup = publish_backup(path, original, before, info)
                backup_identity = snapshot(os.stat(backup))[:2]
                original_version = (backup_identity + snapshot(info)[2:], metadata, before)
                if config_version(backup) != original_version:
                    raise OSError("The original backup failed verification. The live config was left alone.")
                require_steam_closed()
                matches = still_current(path, info, before)
                if matches:
                    require_steam_closed()
                    try:
                        matches = version(os.stat(path)) == version(info)
                    except OSError:
                        matches = False
                if not matches:
                    preserve_edit = True
                    raise ValueError(f"The config changed during the edit. Original copy at {backup}. "
                                     f"Unpublished edit at {staged}.")
                # macOS has no compare-and-exchange for pathnames; keep both
                # complete versions if a writer wins the remaining race.
                exchange(staged, path)
            except BaseException:
                # A signal can arrive after the exchange but before it returns to Python.
                if not preserve_edit and os.path.samestat(os.fstat(replacement.fileno()), os.stat(staged)):
                    os.unlink(staged)
                    if backup is not None:
                        os.unlink(backup)
                raise
            versions = f"Original copy at {backup}. Other version at {staged}."
            try:
                with open(staged, "rb") as displaced:
                    unchanged = (snapshot(info) == snapshot(os.fstat(displaced.fileno()))
                                 and before == displaced.read() and metadata == security_metadata(displaced))
                require_steam_closed()
                if config_version(backup) != original_version:
                    raise OSError("The original backup failed verification.")
                with open(path, "rb") as live:
                    opened = os.fstat(live.fileno())
                    verified = (snapshot(opened) == published and live.read() == after
                                and security_metadata(live) == metadata and version(os.stat(path)) == version(opened))
            except OSError as error:
                raise OSError(f"Could not verify the config. {versions} {error}") from error
            except ValueError as error:
                raise ValueError(f"{error} {versions}") from error
            # Another exchange could displace a newer write. Keep both
            # recovery copies for inspection while Steam is closed.
            if not unchanged or not verified:
                raise ValueError(f"The config changed during the edit. {versions}")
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
