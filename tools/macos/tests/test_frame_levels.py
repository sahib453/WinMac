"""CLI regressions for frame-levels.py using synthetic logs."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "frame-levels.py"
VALID = "winmac_metal: frame levels t=20 n=2 from=60 m=1000,1000 w=30,30\n"
TWO_FRAMES = (
    "2 frames; level median 100.0, bloom median 30; flashes 0 (0 per 1000 frames); "
    "frames no-bloom 0, dark 0, bright 0, black 0; jumps of 10 %+ 0\n"
)


class FrameLevelsTests(unittest.TestCase):
    def run_cli(self, path, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(path), *args],
            capture_output=True, text=True, check=False,
        )

    def analyze(self, log, *args):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "frames.log"
            path.write_text(log, encoding="utf-8")
            return self.run_cli(path, *args)

    def assert_output(self, result, output):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(result.stdout, output)

    def assert_error(self, result, message):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_current_format(self):
        self.assert_output(self.analyze(VALID), TWO_FRAMES)

    def test_old_format(self):
        self.assert_output(self.analyze(VALID.replace(" from=60", "")), TWO_FRAMES)

    def test_empty_log(self):
        self.assert_error(self.analyze(""), "no frame levels in the window")

    def test_no_matching_window(self):
        self.assert_error(self.analyze(VALID, "21", "30"), "no frame levels in the window")

    def test_declared_frame_count_must_match(self):
        log = VALID.replace("n=2", "n=3")
        self.assert_error(self.analyze(log), "declared 3 frames")

    def test_unequal_arrays_cannot_shift_pairing_across_batches(self):
        for whites in ("30", "30,30,30"):
            with self.subTest(whites=whites):
                bad = VALID.replace("w=30,30", "w=" + whites)
                result = self.analyze("unrelated log line\n" + bad + VALID)
                self.assert_error(result, "declared 2 frames")
                self.assertIn("frames.log:2:", result.stderr)

    def test_truncated_record_after_valid_data(self):
        for tail in ("", " w=", " w=30,", " w=30", " w=30,3"):
            with self.subTest(tail=tail):
                truncated = VALID.split(" w=")[0] + tail
                self.assert_error(self.analyze(VALID + truncated), "frames.log:2:")

    def test_invalid_numeric_fields(self):
        for field, invalid in (
            ("t=20", "t=bad"), ("n=2", "n=two"), ("n=2", "n=0"),
            ("from=60", "from=-60"), ("m=1000,1000", "m=1000,,1000"),
            ("w=30,30", "w=30,30oops"), ("w=30,30", "w=30,57601"),
            ("m=1000,1000", "m=2551,1000"), ("m=1000,1000", "m=" + "9" * 400 + ",1000"),
        ):
            with self.subTest(invalid=invalid):
                self.assert_error(self.analyze(VALID.replace(field, invalid)), "frames.log:1:")

    def test_window_is_inclusive_and_skips_damage_outside_it(self):
        log = (
            "winmac_metal: frame levels t=19 n=bad\n"
            + VALID
            + VALID.replace("t=20", "t=21")
            + "winmac_metal: frame levels t=22 n=bad\n"
        )
        self.assert_output(
            self.analyze(log, "20", "21"), TWO_FRAMES.replace("2 frames;", "4 frames;")
        )

    def test_corruption_inside_window_is_an_error(self):
        log = VALID + "winmac_metal: frame levels t=21 n=2 m=1000,1000"
        self.assert_error(self.analyze(log, "20", "21"), "frames.log:2:")

    def test_invalid_timestamp_cannot_be_assigned_to_a_window(self):
        log = VALID + VALID.replace("t=20", "t=?")
        self.assert_error(self.analyze(log, "20", "20"), "invalid frame-level timestamp")

    def test_verbose_output(self):
        log = "winmac_metal: frame levels t=20 n=5 from=0 m=1000,0,1000,1000,1500 w=30,30,1,30,30\n"
        expected = (
            "5 frames; level median 100.0, bloom median 30; flashes 2 (400 per 1000 frames); "
            "frames no-bloom 1, dark 0, bright 1, black 1; jumps of 10 %+ 2\n"
            ".Kn.b\n"
        )
        self.assert_output(self.analyze(log, "-v"), expected)

    def test_unreadable_log(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assert_error(self.run_cli(Path(directory) / "missing.log"), "cannot read")
            self.assert_error(self.run_cli(directory), "cannot read")


if __name__ == "__main__":
    unittest.main()
