"""Exercise the offline mixer summary with synthetic stdin."""
from pathlib import Path
import subprocess
import sys
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "mixer-summary.py"


def interval(rate=187.5, gap=5.34):
    return f"audio diag span_s=2.51 mixer_hz={rate} cpu_pct=900% gap_max_ms={gap}\n"


def summary(log, *args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], input=log,
                          text=True, capture_output=True)


class MixerTests(unittest.TestCase):
    def details(self, log):
        result = summary(log, "--details")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def test_one_long_gap_at_normal_rate(self):
        log = interval() * 19 + interval(gap=24)
        legacy = ("Mixer below 187 Hz in 0/20 intervals\n"
                  "Minimum rate 187.5 Hz, longest mixer gap 24.00 ms\n")
        self.assertEqual(summary(log).stdout, legacy)
        self.assertEqual(self.details(log), legacy.splitlines() + [
            "Interval rates: median 187.50 Hz, p10 187.5 Hz",
            "Below 187 Hz: 0 runs, longest 0 intervals",
        ])

    def test_same_distribution_different_runs(self):
        low = interval(150, 20)
        scattered = (interval() * 3 + low) * 5
        sustained = interval() * 15 + low * 5
        a, b = self.details(scattered), self.details(sustained)
        self.assertEqual(a[:3], b[:3])
        self.assertEqual(a[2], "Interval rates: median 187.50 Hz, p10 150.0 Hz")
        self.assertEqual(a[3], "Below 187 Hz: 5 runs, longest 1 interval")
        self.assertEqual(b[3], "Below 187 Hz: 1 run, longest 5 intervals")

    def test_rank_and_even_median(self):
        log = interval(100) + interval(160) * 9 + interval(187.5) * 10
        self.assertEqual(self.details(log)[2], "Interval rates: median 173.75 Hz, p10 160.0 Hz")

    def test_partial_records_break_runs_but_other_lines_do_not(self):
        low = "audio diag gap_max_ms=12 \033[1mmixer_hz\033[0m=150\n"
        log = (low + "noise\nspatial audio diag full=3\n" + low +
               "audio diag mixer_hz=120\n" + low + "audio diag gap_max_ms=9\n" +
               low + interval(187) + low + "audio diag mixer_hz=1 gap_max_ms=")
        lines = self.details(log)
        self.assertEqual(lines[0], "Mixer below 187 Hz in 5/6 intervals")
        self.assertEqual(lines[2], "Interval rates: median 150.00 Hz, p10 n/a")
        self.assertEqual(lines[3], "Below 187 Hz: 4 runs, longest 2 intervals")

    def test_no_complete_intervals(self):
        for log in ("", "audio diag mixer_hz=150 gap_max_ms="):
            result = summary(log, "--details")
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, "")
            self.assertIn("No complete mixer intervals", result.stderr)


if __name__ == "__main__":
    unittest.main()
