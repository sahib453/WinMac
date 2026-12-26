"""Run with python3 tools/macos/tests/memory-pressure.py."""
from pathlib import Path
import runpy
import unittest

summarize = runpy.run_path(str(Path(__file__).resolve().parents[1] / "memory-pressure.py"))["summarize"]
MEMORY = ("winmac_metal: memory at periodic: device 12.1 GiB allocated of 11.8 GiB working set; "
          "residency set 8.9 GiB in 1194 allocations")
LAZY = ("metal lazy residency (WINMAC_METAL_LAZY_RESIDENCY): steps of large title commits, "
        "and those made resident because something used them frame=5291 steps=165 used=39 mib=5195 resident_mib=1248")
FRAME = " INFO metal frame summary frame=10 fps=25 frame_ms=40 gpu_ms=35 present_ms=1.25 upload_ms=0 hitches=0"
SLOW = " INFO metal frame summary frame=20 fps=8 frame_ms=125 gpu_ms=50 upload_ms=12 hitches=1 worst_ms=180"
HITCH = "metal hitch: a frame longer than WINMAC_METAL_HITCH_MS frame=19 ms=180 gpu_ms=98 upload_ms=38"


def governor(counts="10 of 10", target="11.10"):
    return (f"metal memory governor: target {target} of a budget of 11.84 GiB "
            "(WINMAC_METAL_GOVERNOR_GB; the system's 17.80), the use 11.10 GiB, over it by 0 MiB "
            "(3.20 GiB of the use is outside the residency set: counted, and nothing a pass can let go), "
            f"the highest since the last line 11.23; since the last line: {counts} looks over the target, "
            "2 eviction passes for it")


class MemoryPressure(unittest.TestCase):
    def test_order_and_rounded_target(self):
        output = summarize([FRAME, governor("3 of 10"), MEMORY, LAZY, HITCH, SLOW,
                            governor(), governor(target="11.09"), MEMORY.replace("12.1", "13.4")])
        self.assertIn("23/30", output)
        self.assertIn("allocated 12.1->13.4", output)
        self.assertIn("Before: report 1", output)
        run = output.split("Over: reports 2..3")[1].split("Slowest")[0]
        for value in ("allocated 12.1,", "residency set 8.9", "target 11.1->11.09",
                      "total 5195", "resident 1248", "frame_ms=125 gpu_ms=50 gap=75",
                      "hitch records=1 maxima: ms=180 gpu_ms=98 upload_ms=38"):
            self.assertIn(value, run)
        self.assertIn("Slowest summary (report 2): frame=20", output)

    def test_no_governor_or_cpu_inference(self):
        output = summarize([MEMORY, "audio cpu_ms=999", FRAME, SLOW])
        for value in ("target n/a", "consecutive reports: n/a", "present_ms=1.25[1/2]",
                      "upload_ms=6", "hitches sum=1", "hitch records=0 maxima: ms=n/a"):
            self.assertIn(value, output)
        self.assertNotIn("999", output)

    def test_missing_and_zero(self):
        output = summarize([FRAME.replace("gpu_ms=35", "gpu_ms=n/a").replace("upload_ms", "\033[32mupload_ms\033[0m"),
                            "metal lazy residency frame=10 resident_mib=0", "metal hitch: ms=112 upload_ms=0"])
        for value in ("gpu_ms=n/a gap=n/a", "total n/a, resident 0", "hitches sum=0",
                      "ms=112 gpu_ms=n/a upload_ms=0", "present_ms=1.25 upload_ms=0"):
            self.assertIn(value, output)

    def test_breaks(self):
        for counts in ("0 of 0", "1 of 1", "0 of 2", "9 of 10", "11 of 10", "missing"):
            output = summarize([governor(), governor(counts), governor()])
            self.assertIn("Over: reports 1..1", output)
            self.assertIn("Over: reports 3..3", output)
        self.assertIn("target 0/10", summarize([governor("0 of 10")]))
        self.assertIn("target n/a (counts", summarize([governor("0 of 0")]))

    def test_partial_and_negative_gap(self):
        output = summarize([FRAME.replace("gpu_ms=35", "gpu_ms=45"), "metal frame summary frame=20 gpu_ms=0"])
        self.assertIn("gap=-5[1/2]", output)
        self.assertIn("upload_ms=0[1/2]", output)

    def test_bounded_output_and_tail(self):
        lines = [governor(), governor("0 of 5")] * 4 + [governor(), governor(), SLOW]
        output = summarize(lines)
        self.assertEqual(output.count("Over: reports"), 3)
        self.assertIn("Over: reports 9..10", output)
        self.assertIn("Slowest summary (no closing report)", output)
        self.assertNotIn("frame_ms=125", output.split("Over: reports")[1])

    def test_empty_or_multiple_launches(self):
        for lines in ([], ["unrelated frame=1"], [SLOW, FRAME]):
            with self.assertRaises(ValueError):
                summarize(lines)


if __name__ == "__main__":
    unittest.main()
