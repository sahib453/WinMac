"""Check and summarize stderr from heap-search.sh --transfer."""
import argparse
import json
import re
from pathlib import Path
from statistics import median


def expected_counts(rounds):
    yield 16, 16
    for _ in range(rounds + 6):
        yield 768, 768
    yield 0, 16
    yield 128, 128
    for _ in range(16):
        yield 0, 128
        yield 128, 128
    yield 0, 128
    for _ in range(36):
        yield 256, 256
        yield 0, 256


def check(records, rounds):
    for serial, counts in enumerate(expected_counts(rounds), 1):
        cpu = records.pop((serial, 'cpu'), None)
        gpu = records.pop((serial, 'gpu'), None)
        if not cpu or not gpu:
            raise ValueError(f'Missing pair at serial {serial}')
        if (cpu['uploads'], cpu['downloads']) != counts or cpu['copies'] or cpu['other']:
            raise ValueError(f'Unexpected packet counts at serial {serial}')
        stages = ('lock', 'setup', 'encode', 'residency', 'finish', 'commit')
        sample = {name: cpu[name + '_ns'] for name in stages}
        if sum(sample.values()) != cpu['total_ns'] or min(sample.values()) < 0:
            raise ValueError(f'Invalid CPU timing at serial {serial}')
        submitted, begin, end, callback = (gpu[key + '_ns'] for key in ('submitted', 'begin', 'end', 'callback'))
        if gpu['valid'] != 1 or not 0 < submitted <= begin <= end <= callback:
            raise ValueError(f'Invalid GPU timing at serial {serial}')
        if 8 <= serial < 8 + rounds:
            yield dict(sample, cpu_total=cpu['total_ns'], start_delay=begin-submitted,
                       gpu=end-begin, callback=callback-end)
    if records:
        raise ValueError('Unexpected extra records')


def read(path):
    order = iter((0, 1, 1, 0, 1, 0, 0, 1))
    records = {}
    rounds = None
    with path.open() as log:
        for line in log:
            if line.startswith('winmac_metal: transfer '):
                _, _, kind, *fields = line.split()
                row = {key: int(value) for key, value in (field.split('=') for field in fields)}
                key = row.pop('serial'), kind
                if key in records:
                    raise ValueError(f'Duplicate record {key}')
                records[key] = row
            elif line.startswith('verified transfer='):
                match = re.fullmatch(r'verified transfer=([01]) rounds=([1-9]\d*) errors=0 remaining=0', line.strip())
                if not match or int(match[1]) != next(order, None):
                    raise ValueError(f'Unexpected process marker in {path}')
                if rounds is None:
                    rounds = int(match[2])
                if rounds != int(match[2]) or bool(records) != bool(int(match[1])):
                    raise ValueError(f'Inconsistent trace mode or rounds in {path}')
                if records:
                    yield from check(records, rounds)
    if records or next(order, None) is not None:
        raise ValueError(f'Incomplete run in {path}')


def distribution(values):
    ordered = sorted(value / 1000 for value in values)
    last = len(ordered) - 1
    return dict(median=median(ordered), p95=ordered[last*95//100], p99=ordered[last*99//100])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('logs', nargs='+', type=Path)
    samples = [row for path in parser.parse_args().logs for row in read(path)]
    timings = {key: distribution(row[key] for row in samples) for key in samples[0]}
    print(json.dumps(dict(samples=len(samples), stages_us=timings), indent=2))
