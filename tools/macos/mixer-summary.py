"""Summarize WINMAC_AUDIO_DIAG mixer intervals from one run on stdin."""

import argparse
import re
import statistics
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--details", action="store_true",
                    help="show equally weighted interval rates (p10 needs 10 samples) "
                         "and consecutive below-target runs in log order")
details = parser.parse_args().details

ansi = re.compile(r"\x1b\[[0-9;]*m")
field = re.compile(r"\b(mixer_hz|gap_max_ms)=(\d+(?:\.\d+)?)(?=\s|$)")
samples = slow = 0
lowest = float("inf")
longest = 0.0
rates = []
runs = current = longest_run = 0
for line in sys.stdin.buffer:
    line = ansi.sub("", line.decode(errors="replace"))
    if "audio diag" not in line or "spatial audio diag" in line:
        continue
    values = dict(field.findall(line))
    if len(values) != 2:
        # A partial mixer record leaves continuity unknown.
        current = 0
        continue
    rate = float(values["mixer_hz"])
    samples += 1
    if rate < 187:
        slow += 1
        if current == 0:
            runs += 1
        current += 1
        longest_run = max(longest_run, current)
    else:
        current = 0
    if details:
        rates.append(rate)
    lowest = min(lowest, rate)
    longest = max(longest, float(values["gap_max_ms"]))

if not samples:
    sys.exit("No complete mixer intervals found. Record with WINMAC_AUDIO_DIAG=1.")
print(f"Mixer below 187 Hz in {slow}/{samples} intervals")
print(f"Minimum rate {lowest:.1f} Hz, longest mixer gap {longest:.2f} ms")

if details:
    # Windows vary in length. Give each reported rate one vote, not one per poll.
    rates.sort()
    # Nearest rank ceil(n / 10), zero-based. Avoid repeating the minimum on tiny logs.
    p10 = f"{rates[(samples - 1) // 10]:.1f} Hz" if samples >= 10 else "n/a"
    print(f"Interval rates: median {statistics.median(rates):.2f} Hz, p10 {p10}")
    print(f"Below 187 Hz: {runs} run{'s' if runs != 1 else ''}, "
          f"longest {longest_run} interval{'s' if longest_run != 1 else ''}")
