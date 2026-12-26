"""Exercise replay.sh in a temporary shared checkout without Wine or a build."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class ReplayLock(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.script = root / "test checkout/tools/macos/replay.sh"
        self.script.parent.mkdir(parents=True)
        source = (Path(__file__).resolve().parents[1] / "replay.sh").read_text()
        # Keep Homebrew's real cargo out of the test's PATH.
        cargo_path = 'export PATH="/opt/homebrew/opt/rustup/bin:$PATH"'
        self.assertIn(cargo_path, source)
        self.script.write_text(source.replace(cargo_path, ""))
        self.script.chmod(0o755)
        shared = root / "shared"
        self.wine = shared / "wine-cx/bin/wine"
        self.wine.parent.mkdir(parents=True)
        self.lock = shared / "game.lock"
        self.lock.touch()
        self.env = dict(PATH=f"{root}:/usr/bin:/bin", LOCK=str(self.lock),
                        WINEPREFIX_EXPECTED=str(root / "state/test checkout/wineprefix-replay"))
        self.custom = root / "custom wine"
        for path, body in [
            (root / "zsh", """
                test "$4" = "$LOCK"
                test "$WINMAC_REPLAY_LOCKED" = 1
                test -z "${REENTERED:-}"
                export REENTERED=1
                echo lock
                shift 5
                exec "$@"
            """),
            (root / "cargo", 'echo cargo'),
            (self.wine, """
                test "$WINEPREFIX" = "$WINEPREFIX_EXPECTED"
                echo "$0"
                shift
                printf '%s\\n' "$@"
            """),
        ]:
            path.write_text("#!/bin/sh -e\n" + body)
            path.chmod(0o755)
        self.custom.symlink_to(self.wine)

    def check(self, lock, *args, **env):
        output = subprocess.check_output([self.script, *args], env={**self.env, **env}, text=True)
        expected = ["lock"] if lock else []
        expected.extend(["cargo", str(env.get("WINE", self.wine)), "replay"])
        expected.extend("Z:" + a.replace("/", "\\") if a.startswith("/") else a for a in args)
        self.assertEqual(output.splitlines(), expected)

    def test_gpu(self):
        for args in [
            ("capture",), ("/a capture/frame",),
            ("a --summary b",), ("a --listing b",),
            ("capture", "--image", "/a --summary b.png"),
            ("capture", "--skip-shader", "a --listing b"),
            ("--", "--summary"), ("--", "--listing"),
            ("capture", "--also", "--summary"),
            ("capture", "--also", "--listing=5"),
            ("capture", "--also", "--listing 3..7"),
        ]:
            with self.subTest(args=args):
                self.check(True, *args)

    def test_read_only(self):
        self.check(False, "capture", "--summary")
        self.check(False, "--listing", "3..7", "capture")
        self.check(False, "capture", "--listing=5")
        self.check(False, "--summary", "--", "--listing")
        self.check(False, "capture", "--also", "--", "--summary")

    def test_shared_layout(self):
        self.check(False, "capture", WINMAC_REPLAY_LOCKED="1")
        self.check(True, "capture", WINE=str(self.custom))
        self.lock.unlink()
        self.check(False, "capture")


if __name__ == "__main__":
    unittest.main()
