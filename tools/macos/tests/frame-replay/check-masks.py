import json
from pathlib import Path

for name, grid, active, count in [
    ("center", [64,40], 528, 70), ("edge", [104,58], 4, 70),
    ("empty", [0,1], 0, 4), ("full", [0,1], 0, 4), ("inverse", [104,58], 5504, 70),
]:
    report = json.loads(Path("mask-"+name,"report.json").read_text())
    assert report["bounds_match"] and not report["coverage_changed"]
    assert report["active_groups"] == active and report["expected_grid"] == grid
    assert all(len(run["samples_ms"]) == count for run in report["runs"].values())
    if grid == [104,58]:
        assert 0 < report["probes"] < 10
    else:
        assert report["probes"] == count
for pattern, writes in [("center",30720), ("full",350976)]:
    report = json.loads(Path("exchange-"+pattern,"report.json").read_text())
    assert report["match"] and report["expected_writes"] == writes
    assert set(report["runs"]) == {"original","uniform","bounded27","bounded28"}
    assert all(len(stats["samples_ms"]) == 4 for stats in report["runs"].values())
    assert set(report["probe"]) == {"probe","uniform-probe","bounded-probe"}
    assert all(not diff["vs_cpu"] and not diff["vs_original"] for diff in report["probe"].values())
report = json.loads(Path("ballot-full/report.json").read_text())
assert report["match"] and report["threads"] == 386048
assert set(report["runs"]) == {"uniform","ballot","votes-before","votes-after"}
assert all(len(stats["samples_ms"]) == 4 for stats in report["runs"].values())
assert set(report["probe"]) == {"votes-before","votes-after"}
assert all(not diff["vs_cpu"] and not diff["vs_peer"] for diff in report["probe"].values())
