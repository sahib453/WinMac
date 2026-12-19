import plistlib
from pathlib import Path

record = plistlib.loads(Path("center.wmf2").read_bytes())
record["flags"] = record["flags"][:-4]
Path("short-mask.wmf2").write_bytes(plistlib.dumps(record,fmt=plistlib.FMT_BINARY))
