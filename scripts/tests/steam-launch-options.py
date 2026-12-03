#!/usr/bin/env python3
import importlib.util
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
            self.assertEqual(guard.call_count, 4)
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

    def test_quoted_token_with_spaces_is_idempotent(self):
        token = r'BRIDGEPLAY_TEST=\"a b\"'
        with patch.object(helper, "require_steam_closed"):
            _, backup = self.update(token=token)
            self.assertIsNotNone(backup)
            expected = CONFIG.replace(b"%command%", token.encode() + b" %command%")
            self.assertEqual(self.path.read_bytes(), expected)
            self.assertEqual(self.update(token=token), ({"480"}, None))
        self.assertEqual(self.path.read_bytes(), expected)
        self.assertEqual(
            [path.resolve() for path in self.path.parent.glob("*.bak-bridgeplay-*")],
            [Path(backup).resolve()],
        )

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

    def test_only_edit_the_user_local_config_store(self):
        unrelated = CONFIG.replace(b'UserLocalConfigStore', b'AnotherStore')
        self.path.write_bytes(unrelated + CONFIG)
        with patch.object(helper, "require_steam_closed"):
            self.update()
        self.assertEqual(self.path.read_bytes(),
                         unrelated + CONFIG.replace(b"%command%", b"BRIDGEPLAY_TEST=1 %command%"))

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

    def test_recovery_leaves_a_same_size_rewrite_with_restored_mtime_live(self):
        exchange = helper.exchange
        newer = CONFIG.replace(b"%command%", b"BRIDGEPLAY_TEST=2 %command%")
        swapped = False

        def exchange_then_rewrite(staged, path):
            nonlocal swapped
            exchange(staged, path)
            if not swapped:
                swapped = True
                info = os.stat(path)
                Path(path).write_bytes(newer)
                os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "exchange", exchange_then_rewrite
        ):
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(self.path.read_bytes(), newer)

    def test_recovery_leaves_later_metadata_on_the_live_config(self):
        exchange = helper.exchange
        name = "dev.bridgeplay.config"
        swapped = False

        def exchange_then_change_metadata(staged, path):
            nonlocal swapped
            exchange(staged, path)
            if not swapped:
                swapped = True
                subprocess.run(["/usr/bin/xattr", "-w", name, "new", path], check=True)

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "exchange", exchange_then_change_metadata
        ):
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertIn(TOKEN.encode(), self.path.read_bytes())
        self.assertEqual(subprocess.check_output(["/usr/bin/xattr", "-p", name, self.path]), b"new\n")

    def test_waiting_for_a_displaced_inode_retries_the_live_path(self):
        original = CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%")
        self.path.write_bytes(original)
        latest = self.path.with_name("live.vdf")
        latest.write_bytes(CONFIG)
        flock = helper.fcntl.flock

        def move_live_before_lock(fd, operation):
            if latest.exists():
                latest.replace(self.path)
            flock(fd, operation)

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper.fcntl, "flock", move_live_before_lock
        ):
            _, backup = self.update()
        self.assertIsNotNone(backup)
        self.assertEqual(self.path.read_bytes(), original)

    def test_late_steam_start_leaves_complete_live_config_and_intact_original(self):
        for point in ("initial", "before swap", "during swap", "after swap"):
            with self.subTest(point=point), tempfile.TemporaryDirectory(dir=self.path.parent) as folder:
                path = Path(folder) / "localconfig.vdf"
                path.write_bytes(CONFIG)
                exchange = helper.exchange
                checks = 0
                swaps = 0

                def check_steam():
                    nonlocal checks
                    checks += 1
                    if (point == "initial" and checks == 1
                            or point == "before swap" and checks == 2
                            or point == "during swap" and swaps == 1
                            or point == "after swap" and checks == 4):
                        raise ValueError("Steam started")

                def track_exchange(staged, live):
                    nonlocal swaps
                    swaps += 1
                    exchange(staged, live)

                with patch.object(helper, "require_steam_closed", check_steam), patch.object(
                    helper, "exchange", track_exchange
                ):
                    with self.assertRaisesRegex(ValueError, "Steam started"):
                        helper.update(path, TOKEN, {"480"})
                if point in ("during swap", "after swap"):
                    self.assertEqual(swaps, 1)
                    self.assertEqual(path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))
                    backup, = path.parent.glob("*.bak-bridgeplay-*")
                    self.assertEqual(backup.read_bytes(), CONFIG)
                    displaced, = path.parent.glob("*.displaced-bridgeplay-*")
                    self.assertEqual(displaced.read_bytes(), CONFIG)
                else:
                    self.assertEqual(swaps, 0)
                    self.assertEqual(path.read_bytes(), CONFIG)
                    self.assertEqual(list(path.parent.iterdir()), [path])

    def test_concurrent_write_during_the_post_exchange_process_check_reports_conflict(self):
        newer = CONFIG + b"\r\n"
        replacement = self.path.with_name("steam-new.vdf")
        replacement.write_bytes(newer)
        edited = CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%")

        def replace_after_exchange():
            if self.path.read_bytes() == edited:
                replacement.replace(self.path)

        with patch.object(helper, "require_steam_closed", replace_after_exchange):
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(self.path.read_bytes(), newer)
        backup, = self.path.parent.glob("*.bak-bridgeplay-*")
        self.assertEqual(backup.read_bytes(), CONFIG)

    def test_steam_starting_during_the_config_reread_refuses_exchange(self):
        reread = helper.still_current
        running = False

        def check():
            if running:
                raise ValueError("Steam started")

        def start_steam(*args):
            nonlocal running
            result = reread(*args)
            running = True
            return result

        with patch.object(helper, "require_steam_closed", check), patch.object(
            helper, "still_current", start_steam
        ), patch.object(helper, "exchange", wraps=helper.exchange) as swap:
            with self.assertRaisesRegex(ValueError, "Steam started"):
                self.update()
            swap.assert_not_called()
        self.assertEqual(self.path.read_bytes(), CONFIG)

    def test_preserves_a_complete_replacement_during_the_final_process_check(self):
        for replace_at in (2, 3):
            with self.subTest(replace_at=replace_at), tempfile.TemporaryDirectory(dir=self.path.parent) as folder:
                path = Path(folder) / "localconfig.vdf"
                path.write_bytes(CONFIG)
                latest = CONFIG + b"\r\n"
                replacement = path.with_name("steam-new.vdf")
                replacement.write_bytes(latest)
                checks = 0

                def check():
                    nonlocal checks
                    checks += 1
                    if checks == replace_at:
                        replacement.replace(path)

                with patch.object(helper, "require_steam_closed", check), patch.object(
                    helper, "exchange", wraps=helper.exchange
                ) as swap:
                    with self.assertRaisesRegex(ValueError, "config changed"):
                        helper.update(path, TOKEN, {"480"})
                    swap.assert_not_called()
                self.assertEqual(checks, replace_at)
                self.assertEqual(path.read_bytes(), latest)
                edit, = path.parent.glob("*.displaced-bridgeplay-*")
                self.assertEqual(edit.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))

    def test_refuses_to_overwrite_config_changed_during_staging(self):
        latest = CONFIG + b"\r\n"

        publish = helper.publish_backup

        def change_config(*args):
            backup = publish(*args)
            self.path.write_bytes(latest)
            return backup

        with patch.object(helper, "require_steam_closed"), patch.object(helper, "publish_backup", change_config):
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(self.path.read_bytes(), latest)

    def test_failed_stage_or_exchange_leaves_config_intact(self):
        for operation in ("stage", "exchange"):
            with self.subTest(operation=operation), patch.object(helper, "require_steam_closed"):
                with patch.object(helper, operation, side_effect=OSError("edit failed")):
                    with self.assertRaises(OSError):
                        self.update()
                self.assertEqual(self.path.read_bytes(), CONFIG)
                self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_keeps_config_written_at_the_replacement_boundary(self):
        latest = CONFIG + b"\r\n"
        replacement = self.path.with_name("steam-new.vdf")
        replacement.write_bytes(latest)
        exchange = helper.exchange

        def replace_then_exchange(staged, path):
            if replacement.exists():
                replacement.replace(path)
            exchange(staged, path)

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "exchange", side_effect=replace_then_exchange
        ) as swap:
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(swap.call_count, 1)
        backup, = self.path.parent.glob("*.displaced-bridgeplay-*")
        self.assertEqual(self.path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))
        self.assertEqual(backup.read_bytes(), latest)

    def test_live_config_and_backup_keep_extended_attributes_and_acl(self):
        subprocess.run(["/usr/bin/xattr", "-w", "dev.bridgeplay.config", "metadata", self.path], check=True)
        subprocess.run(["/bin/chmod", "+a", "everyone allow readattr", self.path], check=True)

        with patch.object(helper, "require_steam_closed"):
            _, backup = self.update()
        for path in [self.path, backup]:
            self.assertEqual(subprocess.check_output(
                ["/usr/bin/xattr", "-p", "dev.bridgeplay.config", path]), b"metadata\n")
            self.assertIn(b"everyone allow readattr", subprocess.check_output(["/bin/ls", "-le", path]))

    def test_concurrent_edit_leaves_a_later_live_replacement_in_place(self):
        first = self.path.with_name("steam-first.vdf")
        first.write_bytes(CONFIG + b"\r\n")
        later = self.path.with_name("steam-later.vdf")
        latest = CONFIG + b"\r\n\r\n"
        later.write_bytes(latest)
        exchange = helper.exchange

        def exchange_with_two_writes(staged, path):
            if first.exists():
                first.replace(path)
                exchange(staged, path)
                later.replace(path)
            else:
                exchange(staged, path)

        with patch.object(helper, "require_steam_closed"), patch.object(helper, "exchange", exchange_with_two_writes):
            with self.assertRaisesRegex(ValueError, "config changed"):
                self.update()
        self.assertEqual(self.path.read_bytes(), latest)
        backup, = self.path.parent.glob("*.displaced-bridgeplay-*")
        self.assertEqual(backup.read_bytes(), CONFIG + b"\r\n")

    def test_verification_error_preserves_live_file_and_backup(self):
        exchange = helper.exchange
        swapped = False

        def exchange_then_fail_verification(staged, path):
            nonlocal swapped
            exchange(staged, path)
            swapped = True

        def open_fixture(path, mode):
            if swapped and ".displaced-bridgeplay-" in str(path):
                raise PermissionError("displaced config cannot be read")
            return open(path, mode)

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "exchange", exchange_then_fail_verification
        ), patch.object(helper, "open", open_fixture, create=True):
            with self.assertRaises(OSError):
                self.update()
        self.assertEqual(self.path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))
        backup, = self.path.parent.glob("*.bak-bridgeplay-*")
        self.assertEqual(backup.read_bytes(), CONFIG)

    def test_partial_write_to_displaced_inode_keeps_an_independent_backup(self):
        exchange = helper.exchange
        swapped = False
        with self.path.open("r+b") as writer:
            def exchange_then_truncate(staged, path):
                nonlocal swapped
                exchange(staged, path)
                if not swapped:
                    swapped = True
                    writer.truncate(0)
                    writer.write(b"partial")
                    writer.flush()

            with patch.object(helper, "require_steam_closed"), patch.object(
                helper, "exchange", exchange_then_truncate
            ):
                with self.assertRaisesRegex(ValueError, "config changed"):
                    self.update()
        backup, = self.path.parent.glob("*.bak-bridgeplay-*")
        self.assertEqual(backup.read_bytes(), CONFIG)
        self.assertEqual(self.path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))
        displaced, = self.path.parent.glob("*.displaced-bridgeplay-*")
        self.assertEqual(displaced.read_bytes(), b"partial")

    def test_bad_published_backup_prevents_exchange(self):
        publish = helper.publish_backup

        def publish_then_corrupt(*args):
            backup = publish(*args)
            Path(backup).write_bytes(b"partial")
            return backup

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "publish_backup", side_effect=publish_then_corrupt
        ), patch.object(helper, "exchange", wraps=helper.exchange) as swap:
            with self.assertRaisesRegex(OSError, "backup failed verification"):
                self.update()
        swap.assert_not_called()
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_partial_displaced_config_and_corrupt_backup_leave_the_edit_live(self):
        exchange = helper.exchange

        def exchange_then_damage_backups(staged, path):
            exchange(staged, path)
            Path(staged).write_bytes(b"partial")
            backup, = self.path.parent.glob("*.bak-bridgeplay-*")
            backup.write_bytes(b"corrupt")

        with patch.object(helper, "require_steam_closed"), patch.object(
            helper, "exchange", exchange_then_damage_backups
        ):
            with self.assertRaisesRegex(OSError, "backup"):
                self.update()
        self.assertEqual(self.path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))

    def test_reopening_staged_replacement_failure_leaves_no_temp_files(self):
        def open_fixture(path, mode):
            if ".displaced-bridgeplay-" in str(path):
                raise PermissionError("cannot reopen staged replacement")
            return open(path, mode)

        with patch.object(helper, "require_steam_closed"), patch.object(helper, "open", open_fixture, create=True):
            with self.assertRaisesRegex(PermissionError, "cannot reopen"):
                self.update()
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_interrupted_exchange_keeps_the_displaced_config(self):
        exchange = helper.exchange

        def exchange_then_interrupt(staged, path):
            exchange(staged, path)
            raise KeyboardInterrupt

        with patch.object(helper, "require_steam_closed"), patch.object(helper, "exchange", exchange_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.update()
        backup, = self.path.parent.glob("*.bak-bridgeplay-*")
        self.assertEqual(backup.read_bytes(), CONFIG)
        self.assertIn(TOKEN.encode(), self.path.read_bytes())

    def test_metadata_only_change_at_swap_is_preserved_in_displaced_file(self):
        exchange = helper.exchange
        for command, verify, expected in [
            (["/bin/chmod", "600"], ["/usr/bin/stat", "-f", "%Lp"], b"600"),
            (["/bin/chmod", "+a", "everyone allow readattr"], ["/bin/ls", "-le"], b"everyone allow readattr"),
            (["/usr/bin/xattr", "-w", "dev.bridgeplay.config", "new"], ["/usr/bin/xattr", "-p", "dev.bridgeplay.config"], b"new"),
        ]:
            with self.subTest(command=command):
                self.path.unlink()
                for displaced in self.path.parent.glob("*.displaced-bridgeplay-*"):
                    displaced.unlink()
                self.path.write_bytes(CONFIG)
                self.path.chmod(0o640)
                changed = False

                def change_then_exchange(staged, path):
                    nonlocal changed
                    if not changed:
                        subprocess.run([*command, path], check=True)
                        changed = True
                    exchange(staged, path)

                with patch.object(helper, "require_steam_closed"), patch.object(helper, "exchange", change_then_exchange):
                    with self.assertRaisesRegex(ValueError, "config changed"):
                        self.update()
                self.assertEqual(self.path.read_bytes(), CONFIG.replace(b"%command%", TOKEN.encode() + b" %command%"))
                displaced, = self.path.parent.glob("*.displaced-bridgeplay-*")
                self.assertIn(expected, subprocess.check_output([*verify, displaced]))


if __name__ == "__main__":
    unittest.main()
