#!/usr/bin/env python3
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "launch_options", Path(__file__).resolve().parents[1] / "steam-launch-options.py"
)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)

TOKEN = "BRIDGEPLAY_TEST=1"
CONFIG = (
    b'"UserLocalConfigStore"\r\n{\r\n'
    b'\t"Software"\r\n\t{\r\n'
    b'\t\t"Valve"\r\n\t\t{\r\n'
    b'\t\t\t"Steam"\r\n\t\t\t{\r\n'
    b'\t\t\t\t"apps"\r\n'
    b'\t\t\t\t{\r\n'
    b'\t\t\t\t\t"480"\r\n'
    b'\t\t\t\t\t{\r\n'
    b'\t\t\t\t\t\t"LaunchOptions"\t\t"%command% -arg"\r\n'
    b'\t\t\t\t\t}\r\n'
    b'\t\t\t\t}\r\n\t\t\t}\r\n\t\t}\r\n\t}\r\n}\r\n'
)
EDITED = CONFIG.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%")


class Steam:
    """Answers steam_running from a script of states; the last state repeats."""

    def __init__(self, *states, on_call=None):
        self.states = list(states)
        self.calls = 0
        self.on_call = on_call

    def __call__(self, owner):
        self.calls += 1
        if self.on_call:
            self.on_call(self.calls)
        return self.states.pop(0) if len(self.states) > 1 else self.states[0]


class LaunchOptionsTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(os.path.realpath(folder.name))
        self.path = self.folder / "localconfig.vdf"
        self.path.write_bytes(CONFIG)
        self.path.chmod(0o640)
        sleep = patch.object(helper.time, "sleep")
        sleep.start()
        self.addCleanup(sleep.stop)

    def main(self, *args, steam=None):
        out, err = io.StringIO(), io.StringIO()
        with patch.object(helper, "steam_running", steam or Steam(False)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = helper.main(list(args))
            except SystemExit as exit:
                code = exit.code if isinstance(exit.code, int) else 2
                err.write(str(exit.code))
        return code, out.getvalue(), err.getvalue()

    def apply(self, *ids, token=TOKEN, steam=None, wait=False):
        return self.main(*(["--wait"] if wait else []), str(self.path), token, *(ids or ("480",)),
                         steam=steam)

    def record(self):
        path = Path(helper.record_path(str(self.path)))
        return json.loads(path.read_text()) if path.exists() else None

    def backups(self):
        return sorted(self.folder.glob("localconfig.vdf.bridgeplay-*.bak"))

    def strays(self):
        return [p.name for p in self.folder.iterdir()
                if p.name not in ("localconfig.vdf", helper.LOCK, Path(helper.record_path(str(self.path))).name)
                and not p.name.endswith(".bak")]

    def test_no_matching_app_leaves_bytes_and_inode_alone(self):
        before = self.path.stat()
        code, out, _ = self.apply("999")
        self.assertEqual(code, 0)
        self.assertIn("nothing to change", out)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual((self.path.stat().st_ino, self.path.stat().st_mtime_ns),
                         (before.st_ino, before.st_mtime_ns))
        self.assertEqual(self.backups(), [])
        self.assertIsNone(self.record())

    def test_edit_is_atomic_keeps_mode_and_a_backup_and_is_idempotent(self):
        before = self.path.stat()
        code, out, err = self.apply()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), EDITED)
        self.assertNotEqual(self.path.stat().st_ino, before.st_ino)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o640)
        [backup] = self.backups()
        self.assertEqual(backup.read_bytes(), CONFIG)
        self.assertIn(f"backup at {backup}", out)
        self.assertIsNone(self.record(), "a request satisfied while Steam stayed closed is forgotten")
        self.assertEqual(self.strays(), [])

        self.assertEqual(self.apply()[0], 0)
        self.assertEqual(len(self.backups()), 1, "a token already present writes nothing")
        self.assertEqual(self.apply(token="BRIDGEPLAY_OTHER=1")[0], 0)
        self.assertEqual(len(self.backups()), 2)
        self.assertIn(CONFIG, [b.read_bytes() for b in self.backups()])

    def test_running_steam_defers_the_edit_and_a_later_run_applies_it(self):
        code, _, err = self.apply(steam=Steam(True))
        self.assertEqual(code, helper.DEFERRED)
        self.assertIn("recorded", err)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(self.record(), {TOKEN: ["480"]})
        self.assertEqual(self.backups(), [])
        self.assertEqual(self.strays(), [])

        code, _, err = self.main("--resume", str(self.path))
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), EDITED)
        self.assertIsNone(self.record())

    def test_any_run_for_the_config_reapplies_a_recorded_request(self):
        self.apply(steam=Steam(True))
        code, _, err = self.apply("480", token="BRIDGEPLAY_OTHER=1")
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(),
                         CONFIG.replace(b"%command%", b"BRIDGEPLAY_TEST=1 BRIDGEPLAY_OTHER=1 %command%"))
        self.assertIsNone(self.record())

    def test_indeterminate_process_check_writes_nothing(self):
        for code in (2, 3):
            with self.subTest(code=code), patch.object(
                    helper.subprocess, "run", return_value=subprocess.CompletedProcess([], code)):
                out, err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    self.assertEqual(helper.main([str(self.path), TOKEN, "480"]), 1)
                self.assertEqual(self.path.read_bytes(), CONFIG)
                self.assertEqual(self.backups(), [])

    def test_the_process_check_is_for_the_config_owner(self):
        with patch.object(helper.subprocess, "run",
                          return_value=subprocess.CompletedProcess([], 1)) as run:
            self.assertFalse(helper.steam_running(501))
        self.assertEqual(run.call_args.args[0], ["/usr/bin/pgrep", "-x", "-U", "501", "steam_osx"])

    def test_steam_starting_before_the_rename_leaves_the_config_alone(self):
        # Checked at the start, then again just before the rename.
        code, _, _ = self.apply(steam=Steam(False, True))
        self.assertEqual(code, helper.DEFERRED)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(self.backups(), [])
        self.assertEqual(self.strays(), [])
        self.assertEqual(self.record(), {TOKEN: ["480"]})

    def test_steam_starting_mid_write_keeps_the_request_until_checked(self):
        code, _, err = self.apply(steam=Steam(False, False, True))
        self.assertEqual(code, helper.DEFERRED)
        self.assertIn("Steam started during the edit", err)
        self.assertEqual(self.path.read_bytes(), EDITED, "Steam sees a whole file, old or new")
        self.assertEqual(self.record(), {TOKEN: ["480"]})

        with self.subTest("Steam loaded the old file and wrote it back on quit"):
            self.path.write_bytes(CONFIG)
            code, _, err = self.main("--resume", str(self.path))
            self.assertEqual(code, 0, err)
            self.assertEqual(self.path.read_bytes(), EDITED)
            self.assertIsNone(self.record())

    def test_steam_starting_and_quitting_between_the_checks_is_caught(self):
        def flush_on_quit(call):
            # Steam loaded the old file before the rename and wrote it back as it quit,
            # just before the check after the rename.
            if call == 3:
                self.path.write_bytes(CONFIG)

        code, _, err = self.apply(steam=Steam(False, on_call=flush_on_quit))
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), EDITED)
        self.assertIsNone(self.record())

    def test_steam_writing_as_it_quits_before_the_rename_is_kept(self):
        newer = CONFIG.replace(b"-arg", b"-newer")

        def flush_on_quit(call):
            # Steam quits during the check just before the rename, writing its newer copy.
            if call == 2:
                self.path.write_bytes(newer)

        code, _, err = self.apply(steam=Steam(False, on_call=flush_on_quit))
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), newer.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))
        self.assertIn(newer, [b.read_bytes() for b in self.backups()])
        self.assertEqual(self.strays(), [])

    def swaps(self):
        a, b = self.folder / "swap-a", self.folder / "swap-b"
        a.write_bytes(b"a")
        b.write_bytes(b"b")
        try:
            return helper.swap(str(a), str(b))
        finally:
            a.unlink()
            b.unlink()

    def test_steam_writing_during_the_rollback_is_not_deleted(self):
        if not self.swaps():
            self.skipTest("no atomic swap on this volume; the rename fallback has no rollback")
        swap = helper.swap
        first, second = CONFIG.replace(b"-arg", b"-first"), CONFIG.replace(b"-arg", b"-second")
        calls = []

        def steam_writes_in_place(a, b):
            calls.append(1)
            if len(calls) == 1:
                self.path.write_bytes(first)  # in place, before the swap
            result = swap(a, b)
            if len(calls) == 1:
                self.path.write_bytes(second)  # into our file, before the rollback
            return result

        with patch.object(helper, "swap", steam_writes_in_place):
            code, _, _ = self.apply()
        self.assertNotEqual(code, 0)
        kept = [p.read_bytes() for p in self.folder.iterdir() if p.is_file()]
        self.assertIn(second, kept)
        self.assertIn(first, kept)

    def test_a_failed_rollback_names_the_kept_copy(self):
        if not self.swaps():
            self.skipTest("no atomic swap on this volume")
        swap = helper.swap
        first = CONFIG.replace(b"-arg", b"-first")
        calls = []

        def rollback_fails(a, b):
            calls.append(1)
            if len(calls) > 1:
                raise OSError(5, "Input/output error", b)
            self.path.write_bytes(first)
            return swap(a, b)

        with patch.object(helper, "swap", rollback_fails):
            code, _, err = self.apply()
        self.assertNotEqual(code, 0)
        [kept] = [p for p in self.folder.iterdir() if p.is_file() and p.read_bytes() == first]
        self.assertIn(kept.name, err)

    def test_steam_writing_after_the_last_check_before_the_rename_is_kept(self):
        if not self.swaps():
            self.skipTest("no atomic swap on this volume; the rename fallback loses this write")
        # #5996: Steam starts, writes and quits after the version check and before the
        # rename, while every process check says it's closed.
        version = helper.version
        newer = CONFIG.replace(b"-arg", b"-newer")
        writes = []

        def steam_writes_after(info):
            result = version(info)
            if not writes:
                writes.append(1)
                self.path.write_bytes(newer)
            return result

        with patch.object(helper, "version", steam_writes_after):
            code, _, err = self.apply()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), newer.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))
        self.assertIn(newer, [b.read_bytes() for b in self.backups()])
        self.assertEqual(self.strays(), [])

    def test_a_request_belongs_to_its_own_config(self):
        other = self.folder / "other.vdf"
        other.write_bytes(CONFIG)
        self.apply(steam=Steam(True))
        code, _, err = self.main("--resume", str(other))
        self.assertEqual(code, 0, err)
        self.assertEqual(other.read_bytes(), CONFIG)
        self.assertEqual(self.record(), {TOKEN: ["480"]})
        self.assertEqual(self.main("--resume", str(self.path))[0], 0)
        self.assertEqual(self.path.read_bytes(), EDITED)

    def test_arguments_without_command_stay_after_it(self):
        self.path.write_bytes(CONFIG.replace(b"%command% -arg", b"-dx11 -windowed"))
        self.assertEqual(self.apply()[0], 0)
        self.assertEqual(self.path.read_bytes(),
                         CONFIG.replace(b"%command% -arg", b"BRIDGEPLAY_TEST=1 %command% -dx11 -windowed"))

    def test_steam_that_kept_the_edit_is_verified_without_another_write(self):
        self.apply(steam=Steam(False, False, True))
        inode = self.path.stat().st_ino
        code, out, err = self.main("--resume", str(self.path))
        self.assertEqual(code, 0, err)
        self.assertIn("nothing to change", out)
        self.assertEqual(self.path.stat().st_ino, inode)
        self.assertEqual(len(self.backups()), 1)
        self.assertIsNone(self.record())

    def test_wait_applies_once_steam_quits(self):
        code, _, err = self.apply(wait=True, steam=Steam(True, True, True, False))
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), EDITED)
        self.assertIsNone(self.record())

    def test_wait_reapplies_after_steam_drops_the_edit_on_quit(self):
        def flush_on_quit(call):
            # Call 3 is the check after the rename; Steam then quits, writing what it loaded.
            if call == 5:
                self.path.write_bytes(CONFIG)

        steam = Steam(False, False, True, True, False, on_call=flush_on_quit)
        code, _, err = self.apply(wait=True, steam=steam)
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), EDITED)
        self.assertEqual(len(self.backups()), 2)
        self.assertIsNone(self.record())

    def test_wait_gives_up_after_the_limit_and_keeps_the_request(self):
        with patch.object(helper, "WAIT_LIMIT", 0):
            code, _, _ = self.apply(wait=True, steam=Steam(True))
        self.assertEqual(code, helper.DEFERRED)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(self.record(), {TOKEN: ["480"]})

    def test_a_write_by_someone_else_after_the_read_is_kept(self):
        backup = helper.backup
        newer = CONFIG.replace(b"-arg", b"-newer")
        writes = []

        def writer_races(path, data, like):
            if not writes:
                writes.append(1)
                Path(path).write_bytes(newer)
            return backup(path, data, like)

        with patch.object(helper, "backup", writer_races):
            code, _, err = self.apply()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.path.read_bytes(), newer.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))
        [kept] = self.backups()
        self.assertEqual(kept.read_bytes(), newer)
        self.assertEqual(self.strays(), [])

    def test_a_failed_write_leaves_the_config_and_no_temp_files(self):
        write = helper.write_beside

        def fail_on_config(path, data, like=None, prefix=".bridgeplay-"):
            if like is not None and data != CONFIG:
                raise OSError("disk full")
            return write(path, data, like, prefix)

        with patch.object(helper, "write_beside", fail_on_config):
            code, _, err = self.apply()
        self.assertEqual(code, 1)
        self.assertIn("disk full", err)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(self.strays(), [])
        self.assertEqual(self.record(), {TOKEN: ["480"]})

    def test_a_symlinked_config_stays_a_link(self):
        real = self.folder / "real"
        real.mkdir()
        target = real / "localconfig.vdf"
        self.path.rename(target)
        self.path.symlink_to(target)
        code, _, err = self.apply()
        self.assertEqual(code, 0, err)
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(target.read_bytes(), EDITED)
        self.assertEqual(len(list(real.glob("localconfig.vdf.bridgeplay-*.bak"))), 1)

    def test_quoted_token_with_spaces_is_idempotent(self):
        token = r'BRIDGEPLAY_TEST=\"a b\"'
        self.assertEqual(self.apply(token=token)[0], 0)
        expected = CONFIG.replace(b"%command%", token.encode() + b" %command%")
        self.assertEqual(self.path.read_bytes(), expected)
        self.assertEqual(self.apply(token=token)[0], 0)
        self.assertEqual(self.path.read_bytes(), expected)
        self.assertEqual(len(self.backups()), 1)

    def test_legacy_spelling_counts_as_present(self):
        self.path.write_bytes(CONFIG.replace(b"%command%", b"NOTPROTON_TEST=1 %command%"))
        before = self.path.read_bytes()
        self.assertEqual(self.apply(token="NOTPROTON_TEST=1")[0], 0)
        self.assertEqual(self.path.read_bytes(), before)

    def test_existing_options_are_edited_without_reformatting_the_config(self):
        config = CONFIG.replace(b'"LaunchOptions"', b'  "LaunchOptions"').replace(
            b'-arg"\r\n', b'-arg" // keep\r\n'
        ).replace(b'\t"Software"', b'\t"Description" "first\r\nsecond"\r\n\t"Software"')
        self.path.write_bytes(config)
        self.assertEqual(self.apply()[0], 0)
        self.assertEqual(self.path.read_bytes(),
                         config.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))

    def test_only_edit_the_user_local_config_store(self):
        unrelated = CONFIG.replace(b"UserLocalConfigStore", b"AnotherStore")
        self.path.write_bytes(unrelated + CONFIG)
        self.assertEqual(self.apply()[0], 0)
        self.assertEqual(self.path.read_bytes(), unrelated + EDITED)

    def test_missing_options_are_inserted_in_the_app_not_in_a_nested_block(self):
        nested = b'\t\t\t\t\t\t"nested" { "LaunchOptions" "untouched" }'
        original = b'\t\t\t\t\t\t"LaunchOptions"\t\t"%command% -arg"'
        config = CONFIG.replace(original, nested)
        self.path.write_bytes(config)
        self.assertEqual(self.apply()[0], 0)
        new = b'\t\t\t\t\t\t"LaunchOptions"\t\t"BRIDGEPLAY_TEST=1 %command%"'
        self.assertEqual(self.path.read_bytes(), config.replace(nested, new + b"\r\n" + nested))

    def test_malformed_config_is_left_alone(self):
        self.path.write_bytes(CONFIG[:-5])
        code, _, _ = self.apply()
        self.assertEqual(code, 1)
        self.assertEqual(self.path.read_bytes(), CONFIG[:-5])
        self.assertEqual(self.backups(), [])

    def test_invalid_ids_and_multiline_tokens_are_refused(self):
        for args in [(TOKEN, "not-an-id"), ("first\nsecond", "480")]:
            with self.subTest(args=args):
                code, _, _ = self.main(str(self.path), *args)
                self.assertNotEqual(code, 0)
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertIsNone(self.record())

    def test_print_shows_values_as_typed_in_steam(self):
        self.path.write_bytes(CONFIG.replace(b"%command% -arg", b'%command% -name \\"a b\\"'))
        code, out, err = self.main("--print", str(self.path), TOKEN, "480")
        self.assertEqual(code, 0, err)
        self.assertEqual(out, '480\tBRIDGEPLAY_TEST=1 %command% -name "a b"\n')

    def test_print_only_reads(self):
        before = self.path.stat()
        code, out, err = self.main("--print", str(self.path), 'BRIDGEPLAY_TEST="a b"', "480", "999",
                                   steam=Steam(True))
        self.assertEqual(code, 0, err)
        self.assertEqual(out, '480\tBRIDGEPLAY_TEST="a b" %command% -arg\n')
        self.assertEqual(err, "App IDs missing from this config: 999\n")
        after = self.path.stat()
        self.assertEqual((after.st_ino, after.st_mtime_ns, after.st_ctime_ns),
                         (before.st_ino, before.st_mtime_ns, before.st_ctime_ns))
        self.assertEqual(list(self.folder.iterdir()), [self.path])


if __name__ == "__main__":
    unittest.main()
