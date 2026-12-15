"""Run bridge probes alongside synthetic lighting replay or rescore a completed run."""
import argparse
import hashlib
import json
import re
import runpy
import subprocess
import sys
import time
from pathlib import Path
from statistics import median

macos = Path(__file__).resolve().parents[1]
pace = runpy.run_path(str(macos / "frame-pace.py"))
orders = [(1, 2, 3), (3, 2, 1), (2, 3, 1), (1, 3, 2), (3, 1, 2), (2, 1, 3)]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(directory, check, bridge, abi, count):
    cycles = int(count)
    if cycles <= 0 or cycles % len(orders):
        raise ValueError("Use a positive multiple of six cycles")
    if macos.parents[1] in directory.parents:
        raise ValueError("Choose a new directory outside the checkout")
    directory.mkdir()
    fixture = directory / "input.wmf2"
    replay = macos / "frame-replay.sh"
    subprocess.run([replay, "lighting", fixture], check=True, stdout=sys.stderr, timeout=120)
    inputs = [Path(check), Path(bridge), macos.parents[1] / "target/frame-replay", fixture]
    manifest = dict(abi=int(abi), cycles=cycles, sha256={path.name: digest(path) for path in inputs})
    (directory / "inputs.json").write_text(json.dumps(manifest, indent=2))
    start = time.monotonic_ns()
    with (directory / "cycles.txt").open("w") as timeline:
        for cycle in range(cycles):
            label = f"{cycle:04}"
            order = orders[cycle % len(orders)]
            begin = time.monotonic_ns() - start
            with (directory / f"{label}.txt").open("w") as log:
                load = subprocess.Popen([replay, "compare-raise", fixture, "1000"],
                                        stdout=log, stderr=subprocess.STDOUT)
                try:
                    time.sleep(0.09)
                    for depth in order:
                        base = directory / f"{label}-{depth}"
                        with base.with_suffix(".ns").open("w") as times, base.with_suffix(".log").open("w") as trace:
                            subprocess.run([check, bridge, abi, str(depth)], stdout=times,
                                           stderr=trace, check=True, timeout=30)
                    finish = time.monotonic_ns() - start
                    if load.poll() is not None:
                        raise ValueError(f"Replay ended before probes completed in {label}")
                    if load.wait(timeout=60):
                        raise ValueError(f"Replay failed in {label}")
                finally:
                    if load.poll() is None:
                        load.kill()
                        load.wait()
            print(label, *order, begin, finish, time.monotonic_ns() - start, file=timeline, flush=True)


def read_probe(base, depth, abi):
    lines = base.with_suffix(".log").read_text().splitlines()
    if lines.count(f"verified abi={abi} depth={depth} samples=512 errors=0") != 1:
        raise ValueError(f"Unverified bridge in {base}")
    rows = sorted(row for line in lines if (row := pace["buffer_record"](line)))
    times = [tuple(map(int, line.split())) for line in base.with_suffix(".ns").read_text().splitlines()]
    if [row[0] for row in rows] != list(range(1, 545)) or [serial for serial, _ in times] != list(range(33, 545)):
        raise ValueError(f"Missing or duplicate submission in {base}")
    if pace["buffer_metrics"](rows)["invalid"] or any(value <= 0 for _, value in times):
        raise ValueError(f"Invalid timing in {base}")
    rows = rows[32:]
    elapsed = max(row[-1] for row in rows) - rows[0][1]
    if elapsed <= 0:
        raise ValueError(f"Invalid elapsed time in {base}")
    return rows, [value/1000 for _, value in times], 512e6/elapsed


def aggregate(probes):
    stats = pace["buffer_metrics"](row for rows, _, _ in probes for row in rows)
    stats["cpu_submit_us"] = pace["distribution"](value for _, times, _ in probes for value in times)
    stats["submissions_per_second"] = round(median(rate for _, _, rate in probes), 1)
    stats["median_process_p99_us"] = median(
        pace["buffer_metrics"](rows)["total_us"]["p99"] for rows, _, _ in probes
    )
    return stats


def score(directory):
    manifest = json.loads((directory / "inputs.json").read_text())
    if digest(directory / "input.wmf2") != manifest["sha256"]["input.wmf2"]:
        raise ValueError("Fixture checksum mismatch")
    lines = (directory / "cycles.txt").read_text().splitlines()
    cycles = len(lines)
    if not cycles or cycles % len(orders) or cycles != manifest["cycles"]:
        raise ValueError("Incomplete cycle set")
    probes = {}
    previous = 0
    for cycle, line in enumerate(lines):
        label, first, second, third, begin, finish, end = line.split()
        order = orders[cycle % len(orders)]
        if label != f"{cycle:04}" or tuple(map(int, (first, second, third))) != order:
            raise ValueError(f"Unexpected order at {label}")
        if not previous <= int(begin) < int(finish) < int(end):
            raise ValueError(f"Bad clock at {label}")
        previous = int(end)
        text = (directory / f"{label}.txt").read_text()
        chains = re.findall(r"^chain (\S+) samples=1000 gpu_median_ms=", text, re.M)
        checks = re.findall(r"^\s*(\w+) changed=0/(\d+) max_abs=0 rmse=0 nonfinite_deltas=0$", text, re.M)
        expected = [("points", "62208"), ("sampleZ", "5184"), ("light", "386048")]
        if chains != ["8x8", "16x48"] or checks != expected * 2 or text.count("changed=") != 6:
            raise ValueError(f"Unexpected replay output in {label}")
        for depth in order:
            probes[cycle, depth] = read_probe(directory / f"{label}-{depth}", depth, manifest["abi"])
    report = dict(cycles=cycles, seconds=previous/1e9, submissions=len(probes)*512)
    width = cycles//3
    for phase, indices in (("all", range(cycles)), ("early", range(width)), ("late", range(cycles-width, cycles))):
        report[phase] = {depth: aggregate([probes[cycle, depth] for cycle in indices]) for depth in orders[0]}
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--run", nargs=4, metavar=("CHECK", "BRIDGE", "ABI", "CYCLES"))
    args = parser.parse_args()
    directory = args.directory.resolve()
    try:
        if args.run:
            run(directory, *args.run)
        summary = json.dumps(score(directory), indent=2)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.error(str(error))
    if args.run:
        (directory / "summary.json").write_text(summary + "\n")
    print(summary)
