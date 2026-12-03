#!/usr/bin/env python3
"""Prepend a token to the Steam launch options of the given app IDs.

usage: steam-launch-options.py <localconfig.vdf> <TOKEN> <appid...>

Edits userdata/<id>/config/localconfig.vdf in place. Run it only while Steam
is fully closed (Steam rewrites the file on exit). Writes keep an independent
backup and the displaced file beside the config to preserve concurrent writes.
If Steam starts during the exchange, the edit fails. The original is restored
from the verified backup if the last check still sees this edit. If a write
races that check and the rollback swap, the original becomes live and the
newer file is retained at the reported rollback path. Steam may already have
read the complete edit and can write it back on exit.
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
APPS_PATH = ["software", "valve", "steam", "apps"]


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


def config_version(path, handles):
    def read_version(handle):
        handle.seek(0)
        return snapshot(os.fstat(handle.fileno())), security_metadata(handle), handle.read()

    info = os.stat(path)
    for handle in handles:
        if os.path.samestat(info, os.fstat(handle.fileno())):
            return read_version(handle)
    with open(path, "rb") as handle:
        return read_version(handle)


def recover_exchange(path, backup, expected, published, replacement):
    with open(backup, "rb") as saved:
        if config_version(backup, (saved,)) != expected:
            raise OSError("The original backup failed verification. The live config was left alone.")
        rollback = stage(path, saved, expected[2], os.fstat(saved.fileno()), ".rollback-bridgeplay-")
    rollback_info = os.stat(rollback)
    try:
        version = config_version(rollback, ())
        if version[0][2:] != expected[0][2:] or version[1:] != expected[1:]:
            raise OSError("The staged rollback failed verification. The live config was left alone.")
        if config_version(path, (replacement,)) != published:
            return None
        # Rollback is the only write allowed after a late Steam start. A swap
        # publishes complete bytes and keeps anything displaced by recovery.
        exchange(rollback, path)
        return rollback
    finally:
        if os.path.samestat(rollback_info, os.stat(rollback)):
            os.unlink(rollback)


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
            try:
                fcntl.flock(replacement, fcntl.LOCK_EX)
                # A writer can still hold the original inode after the exchange.
                backup = publish_backup(path, original, before, info)
                backup_identity = snapshot(os.stat(backup))[:2]
                original_version = (backup_identity + snapshot(info)[2:], metadata, before)
                if config_version(backup, ()) != original_version:
                    raise OSError("The original backup failed verification. The live config was left alone.")
                current = os.stat(path)
                if snapshot(info) != snapshot(current) or info.st_ctime_ns != current.st_ctime_ns:
                    raise ValueError("The config changed during the edit. Run the command again.")
                # Steam does not take our file locks. Check just before the swap,
                # then roll back a detected late start from the verified backup.
                require_steam_closed()
                exchange(staged, path)
            except BaseException:
                # A signal can arrive after the exchange but before it returns to Python.
                if os.path.samestat(os.fstat(replacement.fileno()), os.stat(staged)):
                    os.unlink(staged)
                    if backup is not None:
                        os.unlink(backup)
                raise
            versions = f"Original copy at {backup}. Other version at {staged}."
            verification_error = None
            try:
                with open(staged, "rb") as displaced:
                    unchanged = (snapshot(info) == snapshot(os.fstat(displaced.fileno()))
                                 and before == displaced.read() and metadata == security_metadata(displaced))
                with open(path, "rb") as live:
                    verified = (snapshot(os.fstat(live.fileno())) == published and live.read() == after
                                and security_metadata(live) == metadata and snapshot(os.stat(path)) == published)
                require_steam_closed()
                unchanged = unchanged and verified
            except (OSError, ValueError) as error:
                unchanged = False
                verification_error = error
            if not unchanged:
                try:
                    rollback = recover_exchange(path, backup, original_version, (published, metadata, after), replacement)
                    if rollback:
                        versions += f" Rollback displaced file at {rollback}."
                except OSError as error:
                    raise OSError(f"Could not recover the config. {versions} {error}") from error
                if isinstance(verification_error, ValueError):
                    raise ValueError(f"{verification_error} {versions}") from verification_error
                if verification_error is not None:
                    raise OSError(f"Could not verify the config. {versions}") from verification_error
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
