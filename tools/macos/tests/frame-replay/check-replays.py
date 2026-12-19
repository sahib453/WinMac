import json
import plistlib
from pathlib import Path

def record(name):
    return plistlib.loads(Path(name + ".wmf2").read_bytes())

def report(name):
    return json.loads(Path(name, "report.json").read_text())

motion = record("motion")
depth = record("depth-motion")
assert depth["inputs"]["depth"]["source"] == 260
assert motion["inputs"]["depth"]["bytes"] == depth["inputs"]["depth"]["bytes"]
assert motion["outputs"] == depth["outputs"]
assert motion["inputs"]["motion"]["bytes"][:2] == b"\x00\x70"
assert motion["outputs"]["outMotion"]["bytes"][:2] == b"\x00\x00"
assert motion["outputs"]["outDepth"]["bytes"] == motion["inputs"]["depth"]["bytes"]
for name in ("lighting", "reflection"):
    frame = record(name)
    assert frame["inputs"]["light"]["bytes"] != frame["outputs"]["light"]["bytes"]
    assert report(name)["baseline_match"]
    assert Path(name, frame["kernel"] + "-light.bin").read_bytes() == frame["outputs"]["light"]["bytes"]
split = report("profile")
assert split["split"] and split["baseline_match"]
for stage in ("ambient_gather_fast", "ambient_raise_cached"):
    assert len(split["runs"][split["baseline"]][stage]["samples_ms"]) == 3
comparison = report("comparison")
assert set(comparison["runs"]) == {"ambient_gather_fast", "ambient_gather_simd"}
assert all(len(run["samples_ms"]) == 4 for run in comparison["runs"].values())
assert comparison["baseline_match"]
assert record("wide")["outputs"] == record("lighting")["outputs"]
assert record("wide")["dispatch"]["passes"][1]["groups"] == [52,10,1]
for folder, baseline in (("raise", "8x8"), ("raiseProfile", "16x48")):
    test = report(folder)
    assert test["baseline"] == baseline
    assert set(test["runs"]) == {"8x8", "16x48"}
    for variant, run in test["runs"].items():
        assert run["passes"][0] == record("lighting")["dispatch"]["passes"][0]
        assert run["passes"][1]["threads"] == ([8,8,1] if variant == "8x8" else [16,48,1])
        assert all(entry["changed"] == 0 for entry in run["diff"].values())
        assert len((run["ambient_raise_cached"] if test["split"] else run)["samples_ms"]) == 4
lighting = record("lighting")
for failure in ("constants", "dispatch", "length", "reference"):
    frame = record("lighting")
    if failure == "constants":
        frame["constants"] = bytes(116)
    if failure == "dispatch":
        frame["dispatch"]["passes"][0]["groups"][0] += 1
    if failure == "length":
        frame["inputs"]["cells"]["bytes"] = b""
    if failure == "reference":
        pixels = bytearray(lighting["outputs"]["light"]["bytes"])
        pixels[0] ^= 1
        frame["outputs"]["light"]["bytes"] = bytes(pixels)
    Path(failure + ".wmf2").write_bytes(plistlib.dumps(frame,fmt=plistlib.FMT_BINARY))
