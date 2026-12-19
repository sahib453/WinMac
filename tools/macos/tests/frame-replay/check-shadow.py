import json
import struct
from pathlib import Path

for name in ("along", "across", "fractional", "restored"):
    folder = Path(name)
    report = json.loads((folder/"report.json").read_text())
    assert report["match"] and report["synthetic"]
    assert report["native"] == (0 if name == "restored" else 3)
    assert report["native"] + report["fallback"] == 3
    assert report["diff"]["elements"] == 65536
    pixels = (folder/"paired.bin").read_bytes()
    assert pixels == (folder/"dxil.bin").read_bytes()
    assert len(pixels) == 256*256*8
    if name in ("along", "across"):
        edge = struct.unpack_from("<4e",pixels,(175*256+92)*8)
        assert edge[1] == (0.375 if name=="along" else 0.0)
        assert edge[2] == (4.0 if name=="along" else 1.5126953125)
        assert edge[3] == 0.0
