import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "score-window.py"
measure = runpy.run_path(str(SCRIPT))["measure"]


def summary(second, fields):
    return (f"2026-01-01T00:00:{second:02d}.000000Z "
            f"INFO winmac_gpu::metal: metal frame summary {fields}\n")


class ScoreWindowTests(unittest.TestCase):
    def assert_bad_fields(self, fields, error):
        lines = [summary(0, "frame=10 gpu_ms=0.0 gpu_errors=0"), summary(2, fields)]
        with self.assertRaisesRegex(ValueError, error):
            measure(lines, 0, 2)

    def test_requires_complete_numeric_fields(self):
        for key, value in [
            ("frame", "20oops"),
            ("frame", "20=30"),
            ("frame", str(2**64)),
            ("gpu_ms", "2.5ms"),
            ("gpu_ms", "1e3"),
            ("gpu_errors", "1oops"),
            ("gpu_errors", str(2**64)),
        ]:
            with self.subTest(key=key, value=value):
                fields = {"frame": "20", "gpu_ms": "2.5", "gpu_errors": "1"}
                fields[key] = value
                self.assert_bad_fields(" ".join(f"{k}={v}" for k, v in fields.items()), key)

    def test_rejects_duplicate_fields(self):
        for duplicate in ("frame=21", "gpu_ms=2.5", "gpu_errors=bad"):
            with self.subTest(duplicate=duplicate):
                self.assert_bad_fields(
                    f"frame=20 gpu_ms=2.5 gpu_errors=0 {duplicate}",
                    rf"duplicate {duplicate.split('=')[0]}",
                )

    def test_rejects_missing_and_invalid_gpu_times(self):
        with self.subTest(value=None):
            self.assert_bad_fields("frame=20 gpu_errors=0", "missing gpu_ms")
        for value in ("", "NaN", "inf", "-0.1", "1.2.3", "9" * 400):
            with self.subTest(value=value):
                self.assert_bad_fields(f"frame=20 gpu_ms={value} gpu_errors=0", "gpu_ms")

    def test_rejects_gpu_time_that_overflows_when_weighted(self):
        self.assert_bad_fields(f"frame=20 gpu_ms={'9' * 308} gpu_errors=0", "GPU time")

    def test_rejects_cumulative_gpu_error_count_decrease(self):
        lines = [
            summary(0, "frame=10 gpu_ms=0.0 gpu_errors=2"),
            summary(2, "frame=20 gpu_ms=2.5 gpu_errors=1"),
            summary(3, "frame=30 gpu_ms=2.5 gpu_errors=3"),
        ]
        with self.assertRaisesRegex(ValueError, "gpu_errors.*decreased"):
            measure(lines, 0, 3)

    def test_preserves_window_weighting_and_output(self):
        lines = [
            "2026-01-01T00:00:00Z INFO winmac_gpu::metal: startup\n",
            summary(1, "frame=bad gpu_ms=bad gpu_errors=99"),
            summary(2, "\x1b[1mframe\x1b[0m=100 fps=999.00 gpu_ms=99.9 gpu_errors=2"),
            summary(3, "frame=110 gpu_ms=0.0 gpu_errors=2"),
            summary(6, "frame=140 gpu_ms=4.0 gpu_errors=5"),
            summary(7, "frame=bad gpu_ms=bad gpu_errors=0"),
        ]
        expected = "2.00–6.00 s  40 frames  10.00 fps  GPU 3.00 ms/frame  cumulative GPU errors 5"
        self.assertEqual(measure(lines, 2, 6), expected)
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "run.log"
            log.write_text("".join(lines), encoding="utf-8")
            result = self.run_cli(log)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"run.log {expected}\n")
        self.assertEqual(result.stderr, "")

    def test_cli_reports_invalid_log_without_printing_stats(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "bad.log"
            log.write_text(
                summary(2, "frame=10 gpu_ms=0.0 gpu_errors=0")
                + summary(6, "frame=20 gpu_ms=1.0ms gpu_errors=0"),
                encoding="utf-8",
            )
            result = self.run_cli(log, start=0, end=4)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.returncode, 2)
        self.assertIn(f"{log}", result.stderr)
        self.assertIn("gpu_ms", result.stderr)

    def run_cli(self, log, start=2, end=6):
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPT), str(start), str(end), str(log)],
            capture_output=True,
            encoding="utf-8",
            check=False,
        )


if __name__ == "__main__":
    unittest.main()
