#!/usr/bin/env python3
"""Summarize one launch's Metal memory and timing records in log order.

Each governor report closes a window. Untimestamped periodic lines and
five-second summaries are grouped by where they appear, so boundaries are
approximate. Missing log lines cannot be reconstructed.
"""
import argparse
from collections import defaultdict
from itertools import groupby
import re
from statistics import mean

NUMBER = r"([0-9]{1,16}(?:\.[0-9]+)?)"
FIELD = re.compile(r"\b(\w+)=" + NUMBER + r"(?=\s|$)")
PERIODIC = re.compile(
    rf"memory at periodic: device +{NUMBER} GiB allocated of +{NUMBER} GiB working set;"
    rf" residency set +{NUMBER} GiB\b")
TARGET = re.compile(rf"metal memory governor: target {NUMBER} of a budget of")
USE = re.compile(rf"the use {NUMBER} GiB")
LOOKS = re.compile(r"since the last line: (\d{1,20}) of (\d{1,20}) looks over the target")


def windows(lines):
    data = defaultdict(list)
    previous = -1
    for raw in lines:
        line = re.sub(r"\x1b\[[0-9;]*m", "", raw)
        if "metal memory governor: target" in line:
            # The printed GiB values can round to equality even when over.
            target = TARGET.search(line)
            if target:
                data["target"].append(float(target[1]))
            use = USE.search(line)
            if use:
                data["use"].append(float(use[1]))
            counts = LOOKS.search(line)
            if counts:
                over, total = map(int, counts.groups())
                if over <= total and total:
                    data["looks"].append((over, total))
            yield data
            data = defaultdict(list)
        elif "memory at periodic:" in line:
            match = PERIODIC.search(line)
            if match:
                allocated, working, resident = map(float, match.groups())
                data["allocated"].append(allocated)
                data["working"].append(working)
                data["resident"].append(resident)
        elif "metal lazy residency" in line:
            for key, value in FIELD.findall(line):
                if key in ("mib", "resident_mib"):
                    data[key].append(float(value))
        elif "metal frame summary" in line or "metal hitch:" in line:
            row = {key: float(value) for key, value in FIELD.findall(line)}
            if "metal hitch:" in line:
                data["hitch"].append(row)
                continue
            if "frame" in row:
                if row["frame"] <= previous:
                    raise ValueError("expected increasing summary frames from one launch")
                previous = row["frame"]
            if "frame_ms" in row and "gpu_ms" in row:
                row["gap"] = row["frame_ms"] - row["gpu_ms"]
            data["summary"].append(row)
    # The tail has no governor report. Never extend a run into it.
    yield data


def trend(values):
    if not values:
        return "n/a"
    if min(values) == max(values):
        return f"{values[0]:g}"
    return f"{values[0]:g}->{values[-1]:g} (max {max(values):g})"


def stat(rows, key, operation=mean):
    values = [row[key] for row in rows if key in row]
    if not values:
        return "n/a"
    result = f"{operation(values):.10g}"
    return result if len(values) == len(rows) else f"{result}[{len(values)}/{len(rows)}]"


def describe(label, parts):
    data = defaultdict(list)
    for part in parts:
        for key, values in part.items():
            data[key].extend(values)
    frames, hits = data["summary"], data["hitch"]
    numbers = [int(row["frame"]) for row in frames if "frame" in row]
    span = f"{numbers[0]}..{numbers[-1]}" if numbers else "n/a"
    times = " ".join(f"{key}={stat(frames, key)}" for key in
                     ("frame_ms", "gpu_ms", "gap", "present_ms", "upload_ms"))
    return [
        f"{label} | GiB allocated {trend(data['allocated'])}, residency set {trend(data['resident'])}, "
        f"working set {trend(data['working'])}",
        f"  Governor GiB target {trend(data['target'])}, use {trend(data['use'])} | "
        f"lazy cumulative MiB total {trend(data['mib'])}, resident {trend(data['resident_mib'])}",
        f"  Summary frames {span} (n={len(frames)}) means: {times} | max worst_ms={stat(frames, 'worst_ms', max)} "
        f"hitches sum={stat(frames, 'hitches', sum)}",
        f"  Metal hitch records={len(hits)} maxima: ms={stat(hits, 'ms', max)} "
        f"gpu_ms={stat(hits, 'gpu_ms', max)} upload_ms={stat(hits, 'upload_ms', max)}",
    ]


def all_over(part):
    if not part.get("looks"):
        return False
    over, total = part["looks"][0]
    return over == total and total > 1


def summarize(lines):
    parts = list(windows(lines))
    if not any(parts):
        raise ValueError("no Metal memory or frame records found")
    counts = [pair for part in parts for pair in part.get("looks", [])]
    ratio = f"{sum(x for x, _ in counts)}/{sum(y for _, y in counts)}" if counts else "n/a"
    runs = [list(group) for over, group in groupby(range(len(parts)), lambda i: all_over(parts[i])) if over]
    report = describe("Launch", parts)
    report.append(f"Governor looks over target {ratio} (counts available for {len(counts)}/{len(parts)-1} reports).")
    run_count = len(runs) if counts else "n/a"
    report.append(f"All looks over (>1/report), consecutive reports: {run_count} run(s), up to 3 longest shown")
    shown = set()
    for run in sorted(runs, key=len, reverse=True)[:3]:
        start, end = run[0], run[-1] + 1
        if start:
            shown.add(start-1)
            report.extend(describe(f"Before: report {start}", parts[start-1:start]))
        label = f"Over: reports {start+1}..{end}"
        if len(run) == 1:
            shown.add(start)
        if start == 0 and end == len(parts)-1 and not parts[-1]:
            report.append(label + " (all records above)")
        else:
            report.extend(describe(label, parts[start:end]))
    # A long run's averages can hide a short collapse. Keep the timing
    # fields together on the same summary, including with no governor.
    samples = [(row["frame_ms"], i, row) for i, part in enumerate(parts)
               for row in part.get("summary", []) if "frame_ms" in row]
    if samples:
        _, index, slow = max(samples, key=lambda sample: sample[0])
        where = f"report {index+1}" if index < len(parts)-1 else "no closing report"
        keys = ("frame", "frame_ms", "gpu_ms", "gap", "present_ms", "upload_ms", "hitches")
        report.append(f"Slowest summary ({where}): " + " ".join(f"{k}={stat([slow], k)}" for k in keys))
        if len(parts) > 1 and index not in shown:
            report.extend(describe("Its window", [parts[index]]))
    report.append("Approximate log-order windows, not causation. gap = frame_ms - gpu_ms, "
                  "not CPU time. present_ms includes CPU waits. n/a = unavailable.")
    return "\n".join(report)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log")
    args = parser.parse_args()
    try:
        with open(args.log, errors="replace") as source:
            print(summarize(source))
    except (OSError, ValueError) as error:
        parser.error(str(error))
