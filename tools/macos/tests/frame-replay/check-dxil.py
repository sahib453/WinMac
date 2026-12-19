import json
import plistlib
import sys
from pathlib import Path

for name, fixture in [("converted","exact"), ("matrix-wide","matrix-wide")]:
    directory = Path(name)
    report = json.loads((directory/"report.json").read_text())
    assert report["dxil_fnv"] == "e78e489732c0cf68"
    assert report["wide"] == (name == "matrix-wide")
    assert set(report["runs"]) == {"dxil","half4","reference"}
    baseline = (directory/"dxil.bin").read_bytes()
    assert baseline == plistlib.loads(Path(fixture+".wmf2").read_bytes())["expected"]
    for mode, stats in report["runs"].items():
        assert stats["stable"] and len(stats["samples_ms"]) == 3
        assert stats["diff"]["guards_intact"] and not stats["diff"]["nonfinite"]
        if mode == "dxil":
            continue
        candidate = (directory/(mode+".bin")).read_bytes()
        changes = sum(candidate[pos:pos+2] != baseline[pos:pos+2] for pos in range(0,len(baseline),2))
        assert changes == stats["vs_dxil"]["changed"]
        if mode == "reference" or name == "converted":
            assert changes == 0
assert int(sys.argv[1]) == (0 if report["match"] else 2)
