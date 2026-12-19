import plistlib
import struct
from pathlib import Path

frame = plistlib.loads(Path("aligned.wmf2").read_bytes())
def save(name, **updates):
    Path(name).write_bytes(plistlib.dumps({**frame, **updates}, fmt=plistlib.FMT_BINARY))

params = frame["constants"]
assert struct.unpack("<16I", params) == (7,9,13,0,72,264,120,0,7,9,13,0,72,264,120,1)
save("bad-segment.wmf2", constants=params[:32]*2)
save("short.wmf2", right=frame["right"][:-2])
left = bytearray(len(frame["left"]))
right = bytearray(len(frame["right"]))
initial = bytearray(frame["initial"])
truth = bytearray(initial)
for row in range(72):
    struct.pack_into("<e", left, 2*(72+row*264+row), 1)
    struct.pack_into("<e", left, 2*(72+row*264+256+row%8), 2)
    for col in range(120):
        struct.pack_into("<e", right, 2*(104+row*120+col), row-col)
        struct.pack_into("<e", right, 2*(104+(256+row%8)*120+col), row%8+col)
        offset = 2*(56+row*120+col)
        struct.pack_into("<e", initial, offset, 3)
        struct.pack_into("<e", truth, offset, 3+row-col+2*(row%8+col))
save("exact.wmf2", left=bytes(left), right=bytes(right), initial=bytes(initial), expected=bytes(truth))
