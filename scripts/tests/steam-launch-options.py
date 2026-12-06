#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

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
        self.path.chmod(0o440)

    def cli(self, *args):
        return subprocess.run(
            [sys.executable, "-IB", spec.origin, str(self.path), *args],
            capture_output=True, text=True
        )

    def test_cli_prints_paste_ready_options_without_writing_config(self):
        before = self.path.stat()
        result = self.cli('BRIDGEPLAY_TEST="a b"', "480", "999")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '480\tBRIDGEPLAY_TEST="a b" %command% -arg\n')
        self.assertEqual(result.stderr, "App IDs missing from this config: 999\n")
        after = self.path.stat()
        self.assertEqual(self.path.read_bytes(), CONFIG)
        self.assertEqual(
            (after.st_ino, after.st_mtime_ns, after.st_ctime_ns, after.st_mode),
            (before.st_ino, before.st_mtime_ns, before.st_ctime_ns, before.st_mode),
        )
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_cli_refuses_invalid_ids_and_multiline_tokens(self):
        for args in [(TOKEN, "not-an-id"), ("first\nsecond", "480")]:
            with self.subTest(args=args):
                result = self.cli(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
        self.assertEqual(self.path.read_bytes(), CONFIG)

    def test_nested_launch_options_do_not_supply_the_app_value(self):
        config = CONFIG.decode().replace(
            '"LaunchOptions"\t\t"%command% -arg"',
            '"nested" { "LaunchOptions" "untouched" }'
        )
        self.assertEqual(helper.launch_options(config, TOKEN, {"480"}), {"480": TOKEN + " %command%"})

    def test_only_reads_the_user_local_config_store(self):
        config = CONFIG.decode()
        other = config.replace("UserLocalConfigStore", "AnotherStore").replace("-arg", "-other")
        self.assertEqual(
            helper.launch_options(other + config, TOKEN, {"480"}),
            {"480": TOKEN + " %command% -arg"},
        )

    def test_vdf_quotes_and_backslashes_are_decoded_for_the_ui(self):
        value = r'%command% -arg "two words" "C:\Games"'
        escaped = value.replace("\\", "\\\\").replace('"', '\\"')
        config = CONFIG.decode().replace("%command% -arg", escaped)
        self.assertEqual(helper.launch_options(config, TOKEN, {"480"}), {"480": TOKEN + " " + value})

    def test_already_present_tokens_are_idempotent(self):
        for requested, stored in [
            ('BRIDGEPLAY_TEST="a b"', r'BRIDGEPLAY_TEST=\"a b\"'),
            (TOKEN, "NOTPROTON_TEST=1"),
            ("~/.bridgeplay/np-native", "~/.notproton/np-native"),
        ]:
            with self.subTest(requested=requested):
                config = CONFIG.decode().replace("%command%", stored + " %command%")
                expected = stored.replace(r'\"', '"') + " %command% -arg"
                self.assertEqual(helper.launch_options(config, requested, {"480"}), {"480": expected})

    def test_existing_arguments_without_command_are_preserved(self):
        config = CONFIG.decode().replace("%command% -arg", "-arg")
        self.assertEqual(helper.launch_options(config, TOKEN, {"480"}), {"480": TOKEN + " -arg %command%"})

    def test_invalid_config_is_reported_without_suggestions(self):
        config = CONFIG.decode()
        for bad in [
            config[:-3],
            config.replace("-arg", "first\nsecond"),
            config.replace('"LaunchOptions"', '"LaunchOptions" "one" "LaunchOptions"'),
        ]:
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    helper.launch_options(bad, TOKEN, {"480"})


if __name__ == "__main__":
    unittest.main()
