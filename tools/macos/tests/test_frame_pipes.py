"""CLI regression tests for frame attribution, using synthetic bridge records."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "frame-pipes.py"
BATCH = 60
LIT = [100] * BATCH
DARK = LIT[:]
DARK[1] = 0


def csv(values):
    return ",".join(map(str, values))


def levels(start=0, white=DARK, timestamp=10):
    return f"winmac_metal: frame levels t={timestamp} n={BATCH} from={start} m={csv([100] * BATCH)} w={csv(white)}"


def pipes(start=0, values=None, handle="0x8"):
    if values is None:
        values = [2, 0] * (BATCH // 2)
    return f"winmac_metal: frame pipes from={start} {handle}={csv(values)}"


class FramePipesTests(unittest.TestCase):
    def run_log(self, *lines, bounds=()):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "frame.log"
            log.write_text("\n".join(lines) + "\n", encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(SCRIPT), str(log), *bounds],
                capture_output=True, text=True,
            )

    def assert_invalid(self, *lines, diagnostic):
        result = self.run_log(*lines)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn(f"frame.log:{len(lines)}:", result.stderr)
        self.assertIn(diagnostic, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_normal_output_and_timestamp_filter(self):
        result = self.run_log(
            "unrelated stderr",
            "INFO metal: render pipeline made handle=0x8 shaders=[pixel deadbeefdeadbeef]",
            'INFO program first seen stage="pixel" hash="deadbeefdeadbeef" program=bloom',
            pipes(), levels(), pipes(60), levels(60, timestamp=11),
            bounds=("10", "10"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(
            result.stdout,
            "frame.log: 60 frames measured, burst frames: 1 without bloom, 2 beside them with bloom\n"
            "  per frame: without bloom / with bloom   pipeline\n"
            "     0.00 /    2.00   0x8 r:pixel bloom\n"
            "  (1 pipelines differ by half a call a frame or more; 1 pipelines vary at all)\n",
        )

    def test_lit_dark_lit_counts_the_dark_frame_once(self):
        white = LIT[:]
        white[0] = white[10] = 0
        values = [2, 0] * 30
        values[10], values[9], values[11] = 8, 3, 6
        # Frame 0 has one lit neighbor and frame 10 has two. Both dark frames get equal weight.
        result = self.run_log(pipes(values=values), levels(white=white))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 without bloom, 3 beside them with bloom", result.stdout)
        self.assertIn("     5.00 /    3.00   0x8", result.stdout)

    def test_dark_lit_dark_counts_the_shared_lit_frame_once(self):
        white = LIT[:]
        white[20] = white[22] = 0
        values = [2, 0] * 30
        values[20], values[21] = 0, 12
        # The bright middle frame is shared by frames 20 and 22. Its count is one of three.
        result = self.run_log(pipes(values=values), levels(white=white))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 without bloom, 3 beside them with bloom", result.stdout)
        self.assertIn("     1.00 /    4.00   0x8", result.stdout)

    def test_level_lists_must_both_match_declared_count(self):
        records = {
            "short white list": levels(white=DARK[:-1]),
            "both lists shorter than n": levels().replace(" n=60 ", " n=61 "),
        }
        for case, record in records.items():
            with self.subTest(case=case):
                self.assert_invalid(pipes(), record, diagnostic="frame levels")

    def test_pipeline_lists_must_cover_a_full_batch(self):
        for size in (59, 61):
            with self.subTest(size=size):
                self.assert_invalid(levels(), pipes(values=[2] * size), diagnostic="frame pipes")

    def test_overlapping_levels_are_rejected_even_outside_time_window(self):
        for start in (0, 1):
            with self.subTest(start=start):
                result = self.run_log(levels(), levels(start, LIT, timestamp=11), bounds=("10", "10"))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("frame.log:2:", result.stderr)
                self.assertIn("overlap", result.stderr)

    def test_overlapping_counts_for_the_same_handle_are_rejected(self):
        for start in (0, 1):
            with self.subTest(start=start):
                self.assert_invalid(levels(), pipes(), pipes(start), diagnostic="overlap")

    def test_unknown_counts_do_not_bias_averages(self):
        # This batch varies on odd/even frames, but its three bloom samples have equal counts.
        values = [2, 2, 2] + [0, 2] * 28 + [6]
        boundary = LIT[:]
        boundary[0] = 0
        result = self.run_log(
            pipes(values=values), levels(), levels(60, boundary)
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 without bloom, 4 beside them with bloom", result.stdout)
        self.assertIn("(0 pipelines differ", result.stdout)

    def test_known_pairs_keep_explicit_zeros_and_ignore_unknown_neighbors(self):
        boundary = LIT[:]
        boundary[-1] = 0
        result = self.run_log(pipes(values=[2, 0] * 30), levels(white=boundary), levels(60, LIT))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("     0.00 /    2.00   0x8", result.stdout)

    def test_corrupt_records_cannot_be_consumed_as_valid_prefixes(self):
        records = (
            levels() + ",", levels() + "\ufffd", levels().replace(" w=100,0,", " w=100,,"),
            pipes() + "junk", pipes().replace("0x8=", "0x?="), "winmac_metal: frame pipes from=0 0x8=",
        )
        for index, record in enumerate(records):
            with self.subTest(case=index):
                self.assert_invalid(record, diagnostic="frame ")


if __name__ == "__main__":
    unittest.main()
