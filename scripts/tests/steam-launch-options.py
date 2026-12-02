#!/usr/bin/env python3
import importlib.util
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


class LaunchOptionsTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "localconfig.vdf"
        self.path.write_bytes(CONFIG)
        self.path.chmod(0o640)

    def update(self, ids=None, token=TOKEN):
        return helper.update(self.path, token, {"480"} if ids is None else ids)

    def test_no_matching_app_leaves_bytes_and_inode_alone(self):
        before = self.path.stat()
        with patch.object(helper, "require_steam_closed") as guard:
            self.assertEqual(self.update({"999"}), (set(), None))
        guard.assert_not_called()
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(self.path.stat().st_ino, before.st_ino)
        self.assertEqual(self.path.stat().st_mtime_ns, before.st_mtime_ns)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_edit_replaces_inode_and_preserves_bytes_mode_and_unique_backups(self):
        before = self.path.stat()
        with patch.object(helper, "require_steam_closed") as guard:
            done, backup = self.update()
            self.assertEqual(guard.call_count, 2)
            expected = CONFIG.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%")
            self.assertEqual(self.path.read_bytes(), expected)
            self.assertEqual(done, {"480"})
            self.assertEqual(Path(backup).read_bytes(), CONFIG)
            self.assertNotEqual(self.path.stat().st_ino, before.st_ino)
            self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o640)
            self.assertEqual(self.update(), ({"480"}, None))
            _, next_backup = self.update(token="BRIDGEPLAY_OTHER=1")
            self.assertNotEqual(backup, next_backup)
            self.assertEqual(Path(next_backup).read_bytes(), expected)
        self.assertEqual(Path(backup).read_bytes(), CONFIG)
        self.assertFalse(list(self.path.parent.glob(".localconfig.*")))

    def test_running_or_indeterminate_steam_refuses_edit(self):
        for code in (0, 2, 3):
            with self.subTest(code=code), patch.object(
                helper.subprocess, "run", return_value=subprocess.CompletedProcess([], code)
            ):
                with self.assertRaises(ValueError):
                    self.update()
                self.assertEqual(self.path.read_bytes(), CONFIG)
                self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_existing_options_are_edited_without_reformatting_the_config(self):
        config = CONFIG.replace(b'"LaunchOptions"', b'  "LaunchOptions"').replace(
            b'-arg"\r\n', b'-arg" // keep\r\n'
        ).replace(
            b'\t"Software"', b'\t"Description" "first\r\nsecond"\r\n\t"Software"'
        )
        self.path.write_bytes(config)
        with patch.object(helper, "require_steam_closed"):
            self.update()
        self.assertEqual(self.path.read_bytes(),
                         config.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))

    def test_missing_options_are_inserted_in_the_app_not_in_a_nested_block(self):
        nested = b'\t\t\t\t\t\t"nested" { "LaunchOptions" "untouched" }'
        original = b'\t\t\t\t\t\t"LaunchOptions"\t\t"%command% -arg"'
        config = CONFIG.replace(original, nested)
        self.path.write_bytes(config)
        with patch.object(helper, "require_steam_closed"):
            self.update()
        new = b'\t\t\t\t\t\t"LaunchOptions"\t\t"BRIDGEPLAY_TEST=1 %command%"'
        self.assertEqual(self.path.read_bytes(), config.replace(nested, new + b"\r\n" + nested))

    def test_steam_starting_during_staging_refuses_replace(self):
        with patch.object(helper, "require_steam_closed", side_effect=[None, ValueError("Steam started")]):
            with self.assertRaisesRegex(ValueError, "Steam started"):
                self.update()
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertFalse(list(self.path.parent.glob(".localconfig.*")))

    def test_refuses_to_overwrite_config_changed_during_staging(self):
        latest = CONFIG + b"\r\n"

        def change_config():
            self.path.write_bytes(latest)

        with patch.object(helper, "require_steam_closed") as guard:
            guard.side_effect = lambda: change_config() if guard.call_count == 2 else None
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(self.path.read_bytes(), latest)

    def test_failed_backup_or_replace_leaves_config_intact(self):
        for operation, attribute in ((helper, "stage"), (helper.os, "replace")):
            with self.subTest(attribute=attribute), patch.object(helper, "require_steam_closed"):
                stage = helper.stage

                def fail_backup(*args):
                    if args[1] == ".localconfig.":
                        return stage(*args)
                    raise OSError("backup failed")

                failure = fail_backup if attribute == "stage" else OSError("replace failed")
                with patch.object(operation, attribute, side_effect=failure):
                    with self.assertRaises(OSError):
                        self.update()
                self.assertEqual(self.path.read_bytes(), CONFIG)
                self.assertFalse(list(self.path.parent.glob(".localconfig.*")))


if __name__ == "__main__":
    unittest.main()
