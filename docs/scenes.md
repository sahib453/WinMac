# Benchmark scenes

A benchmark scene is a route that WinMac plays by itself, the same way every time, so that two runs can be compared. The
player who runs it needs their own copy of the game and one save in free play.

A scene is one small JSON file with numbers: where to start, the time of day, the weather, a path on foot, a vehicle and
a drive as timed points. **It never holds game files, and no scene is part of this repository.** WinMac.app loads scenes
from the community server, and checks their signature before it plays one.

## Run one

```bash
/usr/bin/python3 tools/macos/benchmark.py scene my-scene.json --exe "/path/to/<title executable>.exe" --name baseline
```

The run uses a private copy of your saves folder; the originals are never written. The game closes by itself. The report
is `~/Library/Application Support/WinMac/Benchmarks/<scene id>/runs/<date>-<name>/result.json`.

- The options for size, lighting and render quality are the ones `benchmark.py --help` lists. `--from-env` takes every
  `WINMAC_*` switch and `RAYS` from the environment as it is instead, and adds only what the benchmark needs.
- A scene file needs `<file>.sig` beside it. `--unsigned` plays one of your own without a signature.
- Compare only results with the same scene **and** version. Two equal runs differ by about 1.5 fps, so run A, B, A, B.
- The run gets no score when the game was paused, the route was missed or the GPU reported an error.

## High Fidelity on M5 Max

Measured on M5 Max only (Apple family 10, 40 GPU cores, 64 GB, 16-inch display). The picture target is **Series X,
2304 × 1440 to 3456 × 2160**, with HDR and hardware rays on. Frame generation is off.
In **Configs → High Fidelity**, choose **FSR 4 Lite** to match the original setup, or **MetalFX temporal**
without an extra install. The preset keeps your Wine runtime. The test Mac used **Native ARM64 (CrossArch)**.
Linear is the final window filter, separate from either upscaler.

### Repeat from Terminal

The original runs used a local ARM64EC build and a modified Metal bridge on macOS 27.3, on AC in High Power mode.
These commands reproduce the settings and route on stock source at `1e07684`, even without the preset UI.
Start with a working [native ARM64 setup](macos-arm64.md) using CrossArch. Install FSR 4 under **Setup** for
the Lite run. Leave F10 picture, HDR and frame-rate settings at Default. On v0.1.19 the preview flags
saved F10 choices that take precedence. The preset keeps your HDR brightness and dark-area adjustments.
In a fresh shell in the checkout, set
`GAME='/full/path/to/your/title.exe'` to your own executable and paste this function.

```bash
high_fidelity() (
    export WINMAC_PREBUILT=0 WINMAC_WINE_ARM64=1 WINMAC_ARM64EC=1 WINMAC_ARM64_TRANSLATOR=crossarch
    export WINMAC_GPU=metal WINMAC_CONSOLE=series-x WINMAC_OUTPUT=3456x2160 WINMAC_UPSCALER_MODE=quality
    export WINMAC_METAL_RETINA=1 WINMAC_METAL_PRESENT_FILTER=linear WINMAC_HDR=1 WINMAC_METALFX_FG=0
    export RAYS=1 RAYS_PLUS=1 WINMAC_CONSERVATIVE_GRID=1 WINMAC_FIDELITYFX_METALFX=temporal
    export WINMAC_CROWD_DENSITY=1.0 WINMAC_TRAFFIC_DENSITY=1.0 WINMAC_DRAW_SCALE=1.0 WINMAC_FRAME_RATE=240
    unset WINMAC_RENDER_SIZE WINMAC_RENDER_SCALE WINMAC_UPSCALER WINMAC_METAL_ASPECT_16_9
    case "$1" in
        lite) export WINMAC_FSR4=412 WINMAC_FSR4_MODE=lite ;;
        metalfx) unset WINMAC_FSR4 WINMAC_FSR4_MODE ;;
        *) echo "Choose lite or metalfx" >&2; return 2 ;;
    esac
    case "$2" in
        play) tools/macos/repro-native.sh "${GAME:?Set GAME to your executable}" ;;
        rush) /usr/bin/python3 -B tools/macos/benchmark.py scene \
            "$HOME/Library/Application Support/WinMac/Scenes/rush-short-v1.json" \
            --exe "${GAME:?Set GAME to your executable}" --from-env --frame-rate 240 --name "High Fidelity $1" ;;
        *) echo "Choose play or rush" >&2; return 2 ;;
    esac
)
```

- **Play.** Run `high_fidelity lite play` or `high_fidelity metalfx play`. Let the shader cache warm up.
- **Measure.** With a free-play save, choose **Benchmarks → Rush Hour, short → Get this scene**. Use signed
  `rush-short` v1 and its adjacent signature. Run `high_fidelity lite rush`, then `high_fidelity metalfx rush`.
  Repeat the pair before drawing conclusions. The app's benchmark button uses a 120 fps limit. These runs use 240.
- **Check.** The 60-second scene sets moving traffic to 38% despite the 100% gameplay setting. Compare only
  valid, comparable results. Check the run's `log.txt` for `first FSR 4 frame encoded` or a MetalFX temporal
  scaler at `2304x1440 -> 3456x2160`. A requested model can fall back. Keep raw logs and personal paths private.

## The file

All times are seconds. The measurement starts at 0; the scene plays from 8 seconds before it to 2 seconds after its end.
Places are x, y, z in metres, headings are radians. This made-up example shows every field; its numbers lead nowhere.

```json
{
  "format": 1,
  "id": "example",
  "version": 1,
  "name": "Example",
  "detail": "A walk and a short drive.",
  "seconds": 30,
  "clock": "12:00",
  "weather": "clear",
  "density": {"people": 1, "vehicles": 0.4},
  "start": {"at": [0, 0, 0], "heading": 0},
  "vehicle": {"model": "0x123456789abcdef0", "at": [0, 20, 0], "heading": 0, "door": [-1, 20, 0]},
  "on_foot": {
    "path": [[-8, 0, 0, 0], [-6, 0, 0, 0], [0, 0, 15, 0], [6, -1, 20, 0]],
    "look": [[-8, 0, 0], [6, -1.5, -0.1]],
    "run": [[-6, 0]],
    "jump": {"at": [0, 5], "direction": [0, 1]}
  },
  "board": {"from": 5, "until": 8, "drive": 11},
  "drive": [[11, 0, 20, 0, 0, 0], [20, 0, 90, 0, 0, 12], [33, 0, 200, 0, 0, 0]],
  "signals": [[20, 0, 95, 0, 80]],
  "leave": []
}
```

| Field | Meaning |
|---|---|
| `id`, `version` | Lower-case letters, digits and `-`. Any change to the route needs a new version: scores of different versions are not compared |
| `name`, `detail` | What the app shows |
| `seconds` | Length of the measurement, 20 to 600 |
| `clock`, `weather` | The start of the day in the game, and one of the game's own weather names |
| `density` | People and moving vehicles, as a share of the game's own number |
| `start` | Where the player begins |
| `vehicle` | The game's number for the model, where it stands, and where the player gets in |
| `on_foot.path` | `[time, x, y, z]`: where the player is. `run` lists the times when they run |
| `on_foot.look` | `[time, heading, pitch]`: where they look |
| `on_foot.jump` | Optional: jump over an obstacle after passing the line through `at` that `direction` crosses |
| `board` | The player gets in between `from` and `until`, and the drive starts at `drive` |
| `drive` | `[time, x, y, z, speed east, speed north]`: a curve goes through these points |
| `signals` | Optional: `[time, x, y, from x, from y]`, a junction that turns green for the vehicle |
| `leave` | Optional: `[time, x, y, z]`, get out at the first time and walk this path |

WinMac refuses a scene whose parts do not fit together, and says why in the log.

## Sign one

The app plays only scenes signed by a key in `tools/macos/launcher/release-signers.txt`:

```bash
sh tools/community/sign-scene.sh my-scene.json ~/.ssh/id_ed25519
```

It writes `my-scene.json.sig`. Then the maintainer adds both to the server (`POST /v1/admin/scenes`).
