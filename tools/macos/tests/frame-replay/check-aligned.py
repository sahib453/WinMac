import json
import sys
from pathlib import Path

for name in ("exact", "aligned"):
    report = json.loads(Path(name, "report.json").read_text())
    assert report["segments"] == 2 and report["synthetic"]
    assert set(report["runs"]) == {"reference", "half4", "simd"}
    for mode, stats in report["runs"].items():
        diff = stats["diff"]
        assert diff["guards_intact"] and not diff["nonfinite"]
        assert diff["elements"] == 72*120 and len(stats["samples_ms"]) == 3
        if name == "exact" or mode == "reference":
            assert diff["changed"] == 0
    assert report["match"] == all(not stats["diff"]["changed"] for stats in report["runs"].values())
assert int(sys.argv[1]) == (0 if report["match"] else 2)
