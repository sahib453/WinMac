from pathlib import Path
import plistlib

frame = plistlib.loads(Path("pair.wmf1").read_bytes())
assert len(frame["planes"]) == 5
assert frame["real"][0:4] == bytes((48, 24, 16, 255))
index = (450 * 1664 + 320) * 4
assert frame["guard"][index:index+4] == frame["real"][index:index+4]
assert frame["planes"]["middle"]["bytes"][index:index+3] == b"\x77" * 3
reference = bytearray(frame["real"])
reference[0] ^= 1
frame["real"] = bytes(reference)
Path("changed.wmf1").write_bytes(plistlib.dumps(frame, fmt=plistlib.FMT_BINARY))
frame["planes"]["motion"]["bytes"] = b""
Path("bad.wmf1").write_bytes(plistlib.dumps(frame, fmt=plistlib.FMT_BINARY))
