# M5 Air 16 GB comparison

Run this on a real 16 GB M5 MacBook Air after setup, with the title's own
executable and the same save, route, camera, output size and room temperature
for all four runs. Keep the Mac plugged in and close other GPU-heavy apps.
Reset Render quality (`WINMAC_UPSCALER_MODE`) and Full detail sun shadows
(`WINMAC_FULL_SUN_SHADOWS`) in the launcher and unset both variables in Terminal.
The default is 930 seconds per run so each run reaches the 15-minute sample.

```sh
bash tools/macos/bench-air-m5.sh "/path/to/<title executable>.exe"
```

The script runs `16gb`, `air-m5-16gb`, `air-m5-16gb`, `16gb` (A/B/B/A),
with `RAYS=0`, FSR 4 off, MetalFX frame generation and settle fixed on, and
`WINMAC_METAL_STATS=1`. It waits 25 seconds between trials. The existing
`bench-native.sh` guard stops a run if the GPU still holds too much memory.
Each trial writes a game log and a `.system.log` with `memory_pressure`,
`vm.swapusage`, and `pmset -g therm` snapshots at 0, 5 and 15 minutes. The
final `score-bench.sh --buckets` output gives mean, p5 and p10 FPS and the
median of each 5-second window's p99 frame time. In the game log, `skipped=` counts pending pipeline uses skipped
after their wait budget expired (`winmac-gpu/src/pipeline/make.rs`).

`50%` maps 1920×1080 to 960×544 because the title rounds dimensions to its
16-pixel grid. The 544-pixel height differs from 540 by four pixels; the
resulting aspect difference is below 0.8%. Keep this target grid and the
existing viewport path unless the on-device image comparison shows a visible
problem.

## Results

| Preset (two runs) | Mean FPS | p5 FPS | p10 FPS | Median window p99 frame time (ms) | `skipped=` total | GPU errors |
|---|---:|---:|---:|---:|---:|---:|
| `16gb` |  |  |  |  |  |  |
| `air-m5-16gb` |  |  |  |  |  |  |

| Preset | Minute | Memory pressure output | Swap used | Thermal output | Notes |
|---|---:|---|---|---|---|
| `16gb` | 0 |  |  |  |  |
| `16gb` | 5 |  |  |  |  |
| `16gb` | 15 |  |  |  |  |
| `air-m5-16gb` | 0 |  |  |  |  |
| `air-m5-16gb` | 5 |  |  |  |  |
| `air-m5-16gb` | 15 |  |  |  |  |

## Accept or revert

- Keep the 50% scale only if p5 and p10 improve consistently in both Air
  trials, no GPU errors appear, and the image remains acceptable at motion
  edges and in HUD/text. Otherwise remove `WINMAC_UPSCALER_MODE=50%` from the
  Air set; the caller can still choose it manually.
- Keep full sun shadows off if p5/p10 or thermal readings improve without an
  unacceptable shadow-quality loss. Otherwise remove the Air set's
  `WINMAC_FULL_SUN_SHADOWS=0` line.
- Keep the existing 16 GB memory settings only if swap does not rise, memory
  pressure is not sustained at the critical level, and `skipped=` stays at
  zero or does not regress against `16gb`. Revert any individual changed
  memory flag whose matched pair worsens those measures.
- Keep the full preset only when both runs show the same direction of change.
  If differences are within run-to-run noise, keep the previously measured
  `16gb` preset as the default choice.

## Offline shader-cache pruning

Close all WinMac sessions first. Locking is off by default. Start each session
with `WINMAC_CACHE_LOCK=1` so it holds a shared lease that blocks pruning.
The prune command requires the switch and cannot detect unlocked sessions. The cap is for translated
shader entries only; Metal binary archives are not touched.

```sh
WINMAC_CACHE_LOCK=1 tools/macos/winmac.sh cache-prune --max-gib 8
```

Pass `--max-gib 0` to disable it. Protect a specific entry with a slash-
separated path relative to the shader cache root:

```sh
WINMAC_CACHE_LOCK=1 tools/macos/winmac.sh cache-prune --max-gib 8 \
  --protect 0123456789abcdef/ab/<remaining-62-hex-key>
```

The prune orders entries by filesystem access time, with modification time
as a lower bound for newly written entries. Filesystems that do not update
access time give oldest-created-first behavior. A protected entry may leave
the cache above the requested limit.
