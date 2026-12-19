import json
from pathlib import Path

for name, hits, fallback in [("native",18,0), ("stride",0,18), ("grid",0,6)]:
    folder = Path(name)
    report = json.loads((folder/"report.json").read_text())
    stats = report["runs"]["preset25"]
    assert report["match"] and stats["stable"] and stats["diff"]["guards_intact"]
    assert stats["native_dispatches"] == hits and stats["fallback_dispatches"] == fallback
    assert (folder/"preset25.bin").read_bytes() == (folder/"dxil.bin").read_bytes()
