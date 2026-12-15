#!/usr/bin/env python3
"""Summarize one Metal log. Each --span START:END selects (START, END] by summary frame."""
import argparse
import json
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path
from statistics import median


def numbers(line):
    return {key: float(value) if "." in value else int(value)
            for key, value in re.findall(r"\b(\w+)=(\d+(?:\.\d+)?)\b", line)}


def stamp(line):
    return datetime.fromisoformat(line.split()[0].replace("Z", "+00:00"))


def utc(value):
    return value.astimezone(timezone.utc).isoformat(timespec="milliseconds")


def distribution(values):
    ordered = sorted(values)
    if not ordered:
        return None
    last = len(ordered) - 1
    return dict(samples=len(ordered), median=median(ordered), p95=ordered[last*95//100],
                p99=ordered[last*99//100], maximum=ordered[-1])


def buffer_record(line):
    match = re.search(r"winmac_metal: cb (\d+)((?: \d+\.\d+){6})(?:\s|$)", line)
    if not match:
        return None
    return (int(match[1]), *(round(float(field)*1000) for field in match[2].split()))


def buffer_metrics(records):
    stages = {name: [] for name in ("to_gpu_us", "gpu_us", "callback_us", "total_us", "kernel_us")}
    invalid = 0
    for _, submit, kernel_start, kernel_end, gpu_start, gpu_end, callback in records:
        if not 0 < submit <= gpu_start <= gpu_end <= callback:
            invalid += 1
            continue
        stages["to_gpu_us"].append(gpu_start-submit)
        stages["gpu_us"].append(gpu_end-gpu_start)
        stages["callback_us"].append(callback-gpu_end)
        stages["total_us"].append(callback-submit)
        if 0 < kernel_start <= kernel_end:
            stages["kernel_us"].append(kernel_end-kernel_start)
    return dict(invalid=invalid, **{name: distribution(values) for name, values in stages.items()})


def sustain_metrics(windows):
    fields = ("peak", "wait_p99_us", "gpu_p99_us", "callback_p99_us",
              "total_p50_us", "total_p99_us", "total_max_us")
    for row in windows:
        if (row["count"] != 256 or not 0 <= row["valid"] <= row["count"]
                or row["first_ns"] > row["last_ns"]
                or max(row["total_p50_us"], row["total_p99_us"]) > row["total_max_us"]
                or (row["valid"] > 2 and row["total_p50_us"] > row["total_p99_us"])):
            raise ValueError("Invalid sustain40 window")
    return dict(windows=len(windows), invalid=sum(row["count"]-row["valid"] for row in windows),
                per_window={field: distribution(row[field] for row in windows if row["valid"])
                            for field in fields},
                worst=max((row for row in windows if row["valid"]),
                          key=lambda row: row["total_p99_us"], default=None))


def residency_metrics(events):
    result = {}
    for phase in sorted({event["phase"] for event in events}):
        rows = [event for event in events if event["phase"] == phase]
        for row in rows:
            parts = sum(row[key] for key in ("lock_us", "drain_us", "commit_us", "request_us"))
            if row["total_us"] < 1000 or not 0 <= row["total_us"]-parts <= 3:
                raise ValueError("Invalid residency41 timing")
        result[phase] = dict(slow=len(rows), worst=max(rows, key=lambda row: row["total_us"]),
                             metrics={key: distribution(row[key] for row in rows)
                                      for key in ("adds", "removes", "lock_us", "drain_us",
                                                  "commit_us", "request_us", "total_us")})
    return result


def parse(lines, sustain=None, residency=None):
    summaries, cold, displays = [], [], []
    submissions, sweeps, buffers = [], [], []
    ticks, hitches = {}, {}
    transfer = None
    verified = translated = 0
    for line in lines:
        line = re.sub(r"\x1b\[[0-9;]*m", "", line)
        if "residency41 slow " in line and residency is not None:
            residency.append(numbers(line.split("residency41 slow ", 1)[1]))
        elif "sustain40 window " in line and sustain is not None:
            sustain.append(numbers(line.split("sustain40 window ", 1)[1]))
        elif "winmac_metal: cb " in line:
            record = buffer_record(line)
            if record:
                buffers.append(record)
        elif "texture sweep" in line and "sweep_us=" in line:
            sweeps.append(numbers(line))
        elif "metal queue timing" in line:
            row = numbers(line)
            submissions.append((row["frame"], 0, row["combined"], row["words"],
                                row["requested"], row["queued"], row["picked"],
                                row["released"], row["entered"], row["returned"]))
        elif " flow936 " in line:
            fields = line.split(" flow936 ", 1)[1].split()
            if len(fields) == 11 and all(field.isdigit() for field in fields):
                submissions.append(tuple(map(int, fields[:4] + fields[5:])))
        elif "metal frame summary" in line:
            row = numbers(line)
            row["end"] = stamp(line)
            if summaries and (row["frame"] <= summaries[-1]["frame"] or row["end"] <= summaries[-1]["end"]):
                raise ValueError("Expected a single launch with increasing summary frames and times")
            if transfer and 0 <= (row["end"]-transfer[0]).total_seconds() < 1:
                row.update(copy_mb=transfer[1], copy_ms=transfer[2])
            summaries.append(row)
            transfer = None
        elif "texture copy-back (" in line:
            match = re.search(r"([\d.]+) MB/frame in ([\d.]+) ms/frame", line)
            if match:
                transfer = stamp(line), float(match[1]), float(match[2])
        elif "metal clean verify:" in line:
            verified += numbers(line)["verify_frames"]
        elif "shader translated" in line:
            translated += 1
            if "cached=false" in line:
                end = stamp(line)
                duration = numbers(line)["ms"]
                match = re.search(r"\bhash=([0-9a-fA-F]+)\b", line)
                if not match:
                    raise ValueError("Missing shader hash in uncached translation")
                shader = match[1]
                cold.append((end-timedelta(milliseconds=duration), end, shader, duration))
        elif "pace32 display " in line:
            displays.append(numbers(line))
        elif "pace32 tick " in line or "metal hitch:" in line:
            target = ticks if "pace32 tick " in line else hitches
            row = numbers(line)
            if row["frame"] in target:
                raise ValueError("Duplicate frame in telemetry")
            target[row["frame"]] = row
    if len(summaries) < 2 and not sustain and not residency:
        raise ValueError("Need two or more complete frame summaries")
    return summaries, cold, displays, ticks, hitches, verified, translated, submissions, sweeps, buffers


def queue_metrics(submissions, start, end):
    rows = []
    invalid = 0
    for frame, detached, count, size, requested, queued, picked, released, entered, returned in submissions:
        if not start < frame <= end:
            continue
        if not (count > 0 and size > 0 and 0 < requested <= queued <= picked <= released <= entered <= returned):
            invalid += 1
            continue
        rows.append(dict(detached=detached, count=count, words=size, enqueue_us=queued-requested,
                         queue_us=picked-queued, held_us=released-picked, prepare_us=entered-picked,
                         bridge_us=returned-entered))
    return dict(batches=len(rows), invalid=invalid, detached=sum(row["detached"] for row in rows),
                wide=sum(row["words"] > 56000 for row in rows),
                merged_held_us=distribution(row["held_us"] for row in rows if row["count"] > 1),
                **{key: distribution(row[key] for row in rows)
                   for key in ("enqueue_us", "queue_us", "held_us", "prepare_us", "bridge_us")})


def detail(start, end, ticks, hitches, displays):
    records = []
    for frame in sorted(frame for frame in ticks if start < frame <= end):
        current = ticks[frame]
        previous = ticks.get(frame-1)
        record = dict(current)
        if previous:
            duration = (current["ns"] - previous["ns"])/1e6
            if duration <= 0:
                raise ValueError("Non-increasing Metal clock")
            record["interval_ms"] = duration
        record.update(hitches.get(frame, {}))
        records.append(record)
    callbacks = [row for row in displays if start < row["frame"] <= end]
    expected = {row["frame"] for row in records if row["ok"]}
    actual = {row["frame"] for row in callbacks if not row["fg"]}
    shown = sorted(row["shown_ns"] for row in callbacks if row["shown_ns"] > 0)
    metrics = {}
    for key in ("interval_ms", "submit_ms", "guard_wait_ms", "upload_ms", "pso_us", "pso_max_us",
                "cb_us", "cb_max_us", "rc_us", "rc_max_us", "fg_us", "real_us", "free_us",
                "free_n", "peak", "pending", "pipes"):
        metrics[key] = distribution(row[key] for row in records if key in row)
    metrics["display_ms"] = distribution((later-earlier)/1e6 for earlier, later in zip(shown, shown[1:]))
    timed = [row for row in records if "interval_ms" in row]
    return dict(ticks=len(records), failed_drawables=sum(not row["ok"] for row in records),
                intervals_over_50ms=sum(row["interval_ms"] > 50 for row in timed) if timed else None,
                intervals_over_100ms=sum(row["interval_ms"] > 100 for row in timed) if timed else None,
                missing_real_callbacks=len(expected-actual), orphan_real_callbacks=len(actual-expected),
                shown=len(shown), generated_shown=sum(row["fg"] for row in callbacks if row["shown_ns"]),
                zero_timestamps=len(callbacks)-len(shown), metrics=metrics,
                longest=sorted(timed, key=lambda row: row["interval_ms"], reverse=True)[:10])


def analyze(data, start, end):
    summaries, cold, displays, ticks, hitches, _, _, submissions, sweeps, buffers = data
    selected = [row for row in summaries if start <= row["frame"] <= end]
    if len(selected) < 2 or selected[0]["frame"] != start or selected[-1]["frame"] != end:
        raise ValueError("Span endpoints must be increasing summary frame numbers")
    first, last = selected[0]["end"], selected[-1]["end"]
    seconds = (last-first).total_seconds()
    frames = end-start
    averages = {}
    for key in ("gpu_ms", "upload_ms", "present_ms", "copy_ms", "copy_mb"):
        if all(key in row for row in selected[1:]):
            averages[key] = sum((row["frame"]-prev["frame"])*row[key]
                                for prev, row in zip(selected, selected[1:]))/frames
    active = sorted((max(first, begin), min(last, finish)) for begin, finish, _, _ in cold
                    if begin < last and finish > first)
    union = 0
    cursor = first
    for begin, finish in active:
        union += max(0, (finish-max(cursor, begin)).total_seconds())
        cursor = max(cursor, finish)
    extras = {"submission": queue_metrics(submissions, start, end)} if submissions else {}
    if buffers and start in ticks and end in ticks:
        extras["command_buffers"] = buffer_metrics(
            row for row in buffers if ticks[start]["ns"] < row[1]*1000 <= ticks[end]["ns"]
        )
    if sweeps:
        events = [row for row in sweeps if start < row["frame"] <= end]
        extras["texture_sweep"] = dict(sweep_us=distribution(row["sweep_us"] for row in events),
                                       candidates=distribution(row["candidates"] for row in events),
                                       empty=sum(row["candidates"] == 0 for row in events))
    return dict(**extras, start=utc(first), end=utc(last), frames=frames, seconds=seconds,
                fps=frames/seconds, mean_ms=1000*seconds/frames, weighted=averages,
                worst_ms=max(row["worst_ms"] for row in selected[1:]),
                skips=sum(row["skipped"] for row in selected[1:]),
                unmap_waits=sum(row["unmap_waits"] for row in selected[1:]),
                gpu_errors=selected[-1]["gpu_errors"]-selected[0]["gpu_errors"],
                cold_starts=sum(first < begin <= last for begin, *_ in cold),
                cold_overlap_seconds=union,
                detail=detail(start, end, ticks, hitches, displays) if ticks else None)


def report(data, spans):
    summaries, cold, _, ticks, hitches, verified, translated, _, _, _ = data
    if not spans:
        spans = [(summaries[0]["frame"], summaries[-1]["frame"])]
    return dict(summary_count=len(summaries), verified_frames=verified, ticks=len(ticks),
                hitch_lines=len(hitches), translations=translated,
                cold=[dict(start=utc(begin), end=utc(finish), shader=shader, ms=duration)
                      for begin, finish, shader, duration in cold],
                spans={f"{start}:{end}": analyze(data, start, end) for start, end in spans},
                windows=[dict(row, end=utc(row["end"])) for row in summaries])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("--span", action="append", default=[])
    args = parser.parse_args()
    try:
        sustain, residency = [], []
        with args.log.open(errors="replace") as logfile:
            data = parse(logfile, sustain, residency)
        spans = [tuple(map(int, item.split(":"))) for item in args.span]
        if spans and len(data[0]) < 2:
            raise ValueError("Frame spans require at least two frame summaries")
        if (sustain or residency) and len(data[0]) < 2:
            result = {}
        else:
            result = report(data, spans)
        if sustain:
            result["sustain40_entire_log"] = sustain_metrics(sustain)
        if residency:
            result["residency41_slow_entire_log"] = residency_metrics(residency)
        print(json.dumps(result, indent=2))
    except (OSError, KeyError, ValueError) as error:
        parser.error(str(error))
