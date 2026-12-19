#!/usr/bin/env python3
"""Which passes differ between a flashing burst's dark frames and its lit ones, from a run with
WINMAC_METAL_FRAME_LEVELS=2 WINMAC_PROGRAM_NAMES=1:
    tools/macos/frame-pipes.py <log> [<from unix s> <to unix s>]
A burst's dark frame: one whose bloom is under half the median of the 31 frames around it, with a frame beside it that
has its bloom (those are its lit frames). Per pipeline (or blit target, or a pipeline's instances), the mean count on
the dark frames and on the lit ones, using neighboring pairs with a recorded count on both frames."""
import os, re, sys, collections
log = sys.argv[1]; tag = os.path.basename(log)
lo = int(sys.argv[2]) if len(sys.argv) > 2 else 0; hi = int(sys.argv[3]) if len(sys.argv) > 3 else 1 << 62
# The bridge's LV_LINE is also the implicit length of each pipeline record.
PIPE_BATCH = 60
CSV = r"[0-9]+(?:,[0-9]+)*"
RECORD = re.compile(r"(?:^|winmac_metal: )(frame levels|frame pipes)\b")
LEVELS = re.compile(
    rf"frame levels t=([0-9]+) n=([0-9]+) from=([0-9]+) m=({CSV}) w=({CSV})"
)
PIPES = re.compile(rf"frame pipes from=([0-9]+) (0x[0-9a-f]+)=({CSV})")


def invalid(line, message):
    sys.exit(f"{log}:{line}: {message}")


white, counts, name, prog = {}, collections.defaultdict(dict), {}, {}
seen_levels = set()
with open(log, errors="replace") as stream:
    for line, l in enumerate(stream, 1):
        record = RECORD.search(l)
        if record and record[1] == "frame levels":
            m = LEVELS.fullmatch(l[record.start(1):].rstrip("\n"))
            if not m:
                invalid(line, "malformed frame levels record")
            timestamp, n, start = map(int, m.groups()[:3])
            means, whites = m[4].split(','), m[5].split(',')
            if len(means) != n or len(whites) != n:
                invalid(line, f"frame levels n={n} has {len(means)} mean and {len(whites)} white samples")
            frames = range(start, start + n)
            # Frame numbers are shared with the untimestamped pipeline records,
            # even when a levels batch falls outside the requested time window.
            if not seen_levels.isdisjoint(frames):
                invalid(line, f"overlapping frame levels starting at {start}")
            seen_levels.update(frames)
            if lo <= timestamp <= hi:
                white.update(enumerate(map(int, whites), start))
            continue
        if record:
            m = PIPES.fullmatch(l[record.start(1):].rstrip("\n"))
            if not m:
                invalid(line, "malformed frame pipes record")
            start, handle, values = int(m[1]), m[2], m[3].split(',')
            if len(values) != PIPE_BATCH:
                invalid(line, f"frame pipes for {handle} has {len(values)} counts, expected {PIPE_BATCH}")
            by = counts[handle]
            if any(f in by for f in range(start, start + PIPE_BATCH)):
                invalid(line, f"overlapping frame pipes for {handle} starting at {start}")
            by.update(enumerate(map(int, values), start))
            continue
        m = re.search(r'program first seen stage="?(\w+)"? hash="?(\w+)"? program=(\S+)', l)
        if m: prog[m.group(2)] = m.group(3); continue
        m = re.search(r"metal: (compute|render) pipeline made handle=(0x[0-9a-f]+) shaders=\[(.*?)\]", l)
        if m: name[m.group(2)] = m.group(1)[0] + ':' + m.group(3)
fr = sorted(white)
def med(v): s = sorted(v); return s[len(s) // 2]
neighbors, high = {}, set()
for k, f in enumerate(fr):
    win = [white[g] for g in fr[max(0, k - 15):k + 16]]
    mw = med(win)
    if mw >= 20 and white[f] < mw / 2:
        nb = [g for g in (f - 1, f + 1) if g in white and white[g] >= mw / 2]
        if nb: neighbors[f] = nb; high.update(nb)
print(f"{tag}: {len(fr)} frames measured, burst frames: {len(neighbors)} without bloom, {len(high)} beside them with bloom")
if not neighbors: sys.exit()
TAGS = {1: 'buffer copy to', 2: 'fill of', 3: 'upload to', 4: 'texture copy to', 5: 'download from', 6: 'UAV clear of', 7: 'instances/groups of'}
def label(h):
    t = int(h, 16) & 7
    if t == 7: return f"{TAGS[t]} " + label(hex(int(h, 16) & ~7))
    if t: return f"{TAGS[t]} {hex(int(h, 16) & ~7)}"
    n = name.get(h, '?')
    return re.sub(r'(compute|vertex|pixel|geometry|mesh) ([0-9a-f]{16})', lambda m: f"{m.group(1)} {prog.get(m.group(2), m.group(2))}", n)
rows = []
for h, by in counts.items():
    # The bridge only emits pipelines with enough even/odd variation per batch.
    # Compare neighbors only when both counts were recorded, including explicit zeros.
    measured_low, measured_high = set(), set()
    for f, adjacent in neighbors.items():
        if f in by:
            lit = [g for g in adjacent if g in by]
            if lit:
                measured_low.add(f)
                measured_high.update(lit)
    if not measured_low:
        continue
    a = sum(by[f] for f in measured_low) / len(measured_low)
    b = sum(by[f] for f in measured_high) / len(measured_high)
    if abs(a - b) >= 0.5: rows.append((b - a, a, b, h))
rows.sort(key=lambda r: -abs(r[0]))
print("  per frame: without bloom / with bloom   pipeline")
for diff, a, b, h in rows[:40]: print(f"  {a:7.2f} / {b:7.2f}   {h} {label(h)[:150]}")
print(f"  ({len(rows)} pipelines differ by half a call a frame or more; {len(counts)} pipelines vary at all)")
