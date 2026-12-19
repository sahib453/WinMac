import json
import plistlib
from pathlib import Path

fixture = plistlib.loads(Path("matrix.wmf2").read_bytes())
report = json.loads(Path("matrices/report.json").read_text())
assert report["synthetic"] and report["match"]
assert set(report["runs"]) == {"reference","encoded","preset24","tiled"}
for name, stats in report["runs"].items():
    assert stats["diff"]["changed"] == 0
    assert stats["diff"]["elements"] == 221184
    assert len(stats["samples_ms"]) == len(stats["cpu_samples_ms"]) == 5
    assert Path("matrices",name+".bin").read_bytes() == fixture["expected"]
original = fixture["expected"]
fixture["expected"] = bytes([original[0]^1])+original[1:]
Path("wrong.wmf2").write_bytes(plistlib.dumps(fixture,fmt=plistlib.FMT_BINARY))
fixture["constants"] = bytes(1200)
Path("unsafe-layout.wmf2").write_bytes(plistlib.dumps(fixture,fmt=plistlib.FMT_BINARY))
