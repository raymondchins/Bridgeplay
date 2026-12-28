# apply.py has to write the same in-place fixes as the app, or the documented recipe stops
# producing the pinned patched hashes. Read without importing apply.py, which needs capstone.
import pathlib, re, sys, unittest

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import shimcheck  # noqa: E402

FIX = re.compile(r'\bNtdllFix\(\s*rva:\s*(0x[0-9a-fA-F_]+),\s*old:\s*\[([^\]]*)\],\s*new:\s*\[([^\]]*)\]')


def hexbytes(array):
    return bytes(int(b, 0) for b in array.split(',') if b.strip()).hex()


def swift_fixes():
    """The app's fixes as {payload file: [(rva, old, new)]}, for patches that have any."""
    found = {}
    for f in sorted((HERE.parent.parent / 'app/Sources').rglob('*.swift')):
        text = f.read_text()
        if 'NtdllFix(' not in text:
            continue
        text = shimcheck.uncommented(text)
        for m in re.finditer(r'\bNtdllPatch\(', text):
            body = text[m.end():shimcheck.closing(text, m.end() - 1)]
            fixes = [(shimcheck.hexint(rva), hexbytes(old), hexbytes(new))
                     for rva, old, new in FIX.findall(body)]
            if len(fixes) != body.count('NtdllFix('):
                raise SystemExit(f"{f.name}: an NtdllFix is not written as rva, old, new literals")
            if fixes:
                payload = re.search(r'\bpayloadResource:\s*"([^"]+)"', body).group(1)
                found[payload + '.bin'] = fixes
    return found


class Fixes(unittest.TestCase):
    def test_apply_writes_the_fixes_the_app_does(self):
        fixes = swift_fixes()
        self.assertTrue(fixes)
        for payload, sites in fixes.items():
            for rva, old, new in sites:
                self.assertEqual(len(old), len(new), f'{payload} {rva:#x}')
        self.assertEqual(shimcheck.pinned(HERE.parent / 'apply.py', 'FIXES_BY_PAYLOAD'), fixes)


if __name__ == '__main__':
    unittest.main()
