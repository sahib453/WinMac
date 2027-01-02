# WinMac

![WinMac: a program window above the layers WinMac, Wine with D3DMetal, Metal and Apple Silicon](docs/images/banner.svg)

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](LICENSE)
[![Join the WinMac community on Fluxer](https://img.shields.io/badge/Fluxer-join%20the%20community-5865F2)](https://fluxer.gg/z1ZmC3sG)

**WinMac** is a compatibility layer that runs an Xbox Series title on Apple Silicon Macs, from files you supply. The layer is a Windows program that runs under CrossOver Wine (x86-64 code through Rosetta 2). GPU work goes through WinMac's own **native Metal backend** (with the title's own ray-traced lighting, run as compute, or on Metal's ray-tracing hardware with bundled shaders), or through Apple's D3DMetal.

**This repository contains no game files, code or assets.** You need your own copy of the title. WinMac is not affiliated with or endorsed by any developer, publisher or platform holder. See [NOTICE](NOTICE).

---

## Documentation

| Guide | What it covers |
|---|---|
| **[Tuning guide](docs/tuning.md)** | Every setting worth changing before and during play: the F10 menu, `settings.ini`, rays, memory presets, the frame-rate counter |
| **[Mac reference](docs/macos.md)** | Controls, game controllers, Wine patches, Metal and Rosetta problems and the switches that fix them |
| **[Native ARM64 (optional)](docs/macos-arm64.md)** | Guided setup (`tools/macos/setup-arm64.sh`) for running natively on ARM64 Wine 12 + ARM64EC (CrossArchitecture.framework or FEX) on macOS 27+ |
| **[Benchmark scenes](docs/scenes.md)** | What a benchmark scene is, how to run one, and how WinMac checks it |
| **[Architecture](docs/architecture.md)** | How the loader, runtime, GPU layer and shader translator fit together |
| **[Asset policy](docs/asset-policy.md)** | What may and may not be committed |
| **[Developing](DEVELOPING.md) / [Contributing](CONTRIBUTING.md)** | Building, tests, the rules for a change |

---

## Requirements

- Apple Silicon Mac (M1 or newer), macOS 15 or newer. Measured mostly on a Mac mini M5 Pro with 24 GB.
- Rosetta 2 (`softwareupdate --install-rosetta`).
- For the ready-built engine that WinMac.app installs: 4 GB of free disk space.
- To build it yourself instead: the Xcode command line tools, [Homebrew](https://brew.sh) and about 15 GB. The first `./setup.sh` run takes about an hour.
- Apple's **Game Porting Toolkit 4.0 beta 3 or newer** (the `.dmg`, left unopened in `~/Downloads`).
- When you build it yourself: an `x86_64-w64-mingw32` C compiler for the Windows side of the Metal bridge (`brew install mingw-w64`, or llvm-mingw).
- Your own copy of the title, in its original folder layout.

## Start with the macOS launcher

[Download WinMac for Apple Silicon](https://github.com/sahib453/WinMac/releases/latest). Choose the **WinMac-v…-macOS-arm64.zip** asset for the prebuilt launcher. GitHub’s automatic source archives only include the source files. Read **START HERE.txt** after extracting the ZIP.

If your download includes **WinMac.app**, extract the whole folder to a writable location and keep the app beside `setup.sh`. A source checkout can build the app first with **Build Launcher.command** once the Xcode Command Line Tools are installed.

WinMac checks GitHub for a newer stable release when it opens. If GitHub doesn’t answer, it checks the Radicle mirror and installs only a release signed by the maintainer, after building the launcher on your Mac (a few minutes). Choose **Update & Restart** to download and verify the release, update the launcher and sources, and rebuild the Metal bridge if installed. Finish setup or stop the game first. **Later** dismisses the offer. To retry, use **WinMac → Check for Updates…**. If the shader translator changed, expect another shader warm-up on the next game start.

Updates keep your settings, Wine prefix, saves and logs. Saves, F10 settings and controls are in one **saves folder** outside every Wine prefix (`~/Library/Application Support/WinMac/Saves`), shared by Rosetta 2 and Native ARM64 Wine. **Setup → Saves** shows it and moves it to another folder; the first start brings in the saves already in your Wine prefixes and leaves those copies in place. When two copies differ, the newest saves are used and the other copy is kept in the folder's `Backups`. To keep saves inside the Wine prefix instead, set `WINMAC_SAVES_FOLDER=0`. ZIP installations keep replaced files in a hidden `.winmac-backup-*` folder. Git checkouts update only when tracked files are clean and the current branch can fast-forward to the release tag.

**If macOS cannot verify the developer**, open WinMac.app once and dismiss the warning. This preview is not notarized. Only proceed if you trust the source and are confident the files are intact. Go to **Apple menu → System Settings → Privacy & Security → Security**, find WinMac and click **Open Anyway**. Authenticate if asked and confirm **Open**. This creates an exception for WinMac. If macOS reports malware or damage, stop. See [Apple’s guidance](https://support.apple.com/en-us/102445) and [START HERE.txt](START%20HERE.txt).

WinMac.app always uses native Metal. On a fresh installation the **Setup** page leads you through four steps:

1. **Check this Mac**: chip, memory, free space and Rosetta 2.
2. **Get Apple’s Game Porting Toolkit**: only Apple may hand it out, so you download the `.dmg` yourself with a free Apple Account and leave it in Downloads. WinMac finds it there.
3. **Install the engine**: Wine, WinMac and the Metal bridges come ready-built from the release of the same version. It takes a few minutes and 4 GB, and needs no Homebrew or Xcode tools. **Build it from source instead** runs `setup.sh`, which takes about an hour and 15 GB.
4. **Choose your game**: pick or drop the folder that holds your own copy. WinMac finds the right `.exe` in it.

Setup saves a log in `bench-logs/`, and a step that stops can be started again. Native ARM64 Wine (recommended on macOS 27 or newer) and FSR 4 are further parts on the same page. ARM64 Wine comes ready-built like the engine and needs 4 GB and the Game Porting Toolkit 4.0, beta 4 or newer; FSR 4 is compiled on your Mac, so it needs Apple’s developer tools. Once ARM64 Wine is installed the app uses it by default, and Rosetta 2 can be chosen again under **Settings → Speed and memory → Wine runtime**. An update of the app offers its own ready-built engine again; an engine built from source is rebuilt as before.

Once setup finishes, open **Play** and choose how the game should run. One of the three choices, **More fps**, **Balanced** or **Best picture**, is recommended for your Mac and set on a new installation; each shows what it changes first and can be undone. The **Tuning guide** page says what to try next. On native Metal, press **F10** or **fn + F10** in game for quick settings. Read step 5 below before the first launch.

## Quick start

1. **Get Apple's Game Porting Toolkit** `.dmg` from [developer.apple.com](https://developer.apple.com/games/game-porting-toolkit/) (any Apple account) into `~/Downloads`.
2. **Build everything**: Wine, D3DMetal, WinMac and the Metal bridge. About an hour the first time; finished steps are skipped when you run it again.
   ```bash
   ./setup.sh
   ```
3. **Open WinMac.app** in the WinMac folder. Choose your own game’s `.exe` outside the repository, review the launch options and click **Play game**. If the executable is in a subfolder, select the main game folder under **Setup**. Skip to step 5 for the first start.

   Already set up? Double-click **Build Launcher.command** in Finder to build or update the app by itself. Keep the app beside `setup.sh`. You can drag it to the Dock. It saves your choices locally, passes the game folder directly to Wine and leaves `winmac.toml` alone. **Default** follows the launch scripts and game settings. **All switches** explains every switch of the scripts and guides. **Log** shows recent output and a copyable command. Turn on the log under **Settings → Game** to keep the full log in `bench-logs/`.

   **For command-line play**, setup makes `winmac.toml` from `winmac.example.toml`: set `game_dir` in it to your game folder (outside this repository). `tools/macos/winmac.sh config` shows what was read.
   The patches WinMac places in the title's code (the streaming pager, mip streaming, the recording threads, the lookup guard and others) take their offsets from tables built in for the supported build; every patch compares the bytes it replaces first, so another build is left as it is. A **title profile** (a TOML file of those offsets, `crates/winmac-core/src/profile.rs`) takes their place where it has a section, You need none to play. Name one with `title_profile` in `winmac.toml` (or `WINMAC_TITLE_PROFILE`), or put it in `<data_dir>/profiles/`; the start-up line `title profile` says whether it was found and matches your executable, and each patch's line says `from the profile` or `built in`.
4. **Play on the native Metal backend** with the measured defaults:
   ```bash
   tools/macos/repro-native.sh "/path/to/<title executable>.exe"
   ```
   Or keep a log of the session in `bench-logs/<name>.log`:
   ```bash
   WINMAC_GAME_EXE="/path/to/<title executable>.exe" tools/macos/play-logged.sh mysession
   ```
5. **Wait for shader preparation.** On the first native Metal launch, WinMac translates the shader pack before starting the game automatically. This can take several minutes. Subsequent launches reuse the cache. Metal builds pipelines as you play, so new effects can still cause short pauses.

Using an AI agent? Point it at [AGENTS.md](AGENTS.md): it has the setup, the run command, the defaults and what to tell you about the first run.

`tools/macos/play-main-mac.sh "<title executable>"` alone runs the D3DMetal path, which has no Metal ray tracing.

---

## Shader preparation

The launcher’s **Shader cache** setting defaults to **Automatic**. WinMac reads
`shaders.rpf` beside the executable when needed. It skips the scan after a successful
pass for the same pack revision, translator and translation settings. A missing
pack or failed automatic pass falls back to in-game translation. Unsupported
shaders and runtime variants may still need work during play.

| Setting | Environment | Behavior |
|---|---|---|
| Automatic | `WINMAC_PREWARM=auto` | Prepare when needed, then launch |
| Rescan before launch | `WINMAC_PREWARM=1` | Recheck the pack even if already prepared |
| Prepare only | `WINMAC_PREWARM=only` | Recheck the pack and exit before gameplay |
| Prepare all | `WINMAC_PREWARM=pipelines` | Also make every Metal pipeline of the pack, then exit |
| All pipelines before launch | `WINMAC_PREWARM=full` | The same, then launch |
| Off | `WINMAC_PREWARM=0` | Skip preparation and use existing cache entries |

To prepare shaders separately, use the same graphics settings as for play.

```sh
WINMAC_PREWARM=only tools/macos/repro-native.sh "/path/to/game.exe"
```

Closing the progress window leaves preparation running. `WINMAC_PREWARM_WINDOW=0`
hides it. `WINMAC_PREWARM_JOBS` sets the worker count (default 4).

Automatic preparation makes the compute pipelines and leaves the graphics ones to
gameplay, so the first drive through a new place stutters. **Prepare all**
(WinMac.app: **Settings → Speed and memory**) makes those too. It takes a few
minutes and about 1.7 GB of disk; `docs/tuning.md` has the numbers.

When updating an existing build, rebuild the bridge before running.

```sh
sh tools/macos/metal-bridge.sh target/metal "$(brew --prefix)/bin/x86_64-w64-mingw32-gcc"
```

## Tune before you play

Everything below has a working default; change it only if your Mac or your taste differs. Full details: **[docs/tuning.md](docs/tuning.md)**.

| What | How | Default |
|---|---|---|
| **Settings menu over the game** | **F10** (fn+F10 on a Mac keyboard), or a pad's **View + Menu** together | on (`WINMAC_SETTINGS_MENU=0` turns it off) |
| **Skip intro** | **WinMac.app → Settings → Game → Skip intro**, or `WINMAC_SKIP_INTRO=1` before launch | off |
| **Ray-traced lighting** | `RAYS=compute` before the launcher: the title's own ray programs. No shader files are needed. See [Lighting modes](#lighting-modes) for every mode, its command and which to choose | off: the stand-in lighting |
| **Aspect ratio** (native Metal) | **Settings → Aspect ratio** in WinMac.app. Select **Stretch to fill** or set `WINMAC_METAL_ASPECT_16_9=0` to use the whole screen. | Fit 16:9 with black bars where needed |
| **Render quality** | **Settings → Render quality** or `WINMAC_UPSCALER_MODE=quality` for the game’s original render size | Balanced (58%) |
| **Single game effects** | `WINMAC_TITLE_SET="volumetrics_quality=0,shadow_soft_shadows=0"` writes single settings of the game over its own preset; `WINMAC_TITLE_DUMP=1` logs every name and value. Unknown or bad entries are logged and ignored. Effects not checked in play | the game’s own |
| **Output size** | `WINMAC_OUTPUT=1280x720` (or `1664x936`) | the title's own, 1920x1080 |
| **Frame generation** | F10 > Frame generation (MetalFX, macOS 26 or newer), or `WINMAC_METALFX_FG=0` | on |
| **Adaptive frame generation** | F10 > Speed > Steady frame rate (60, 80 or 120 a second), or WinMac.app > Settings > Picture. An even rate while the game's own goes up and down. Applies to: Apple family 10 (M5), measured on M5 Pro only | off |
| **3x or 4x frame generation** | F10 > Speed > Frame generation multiplier, or WinMac.app > Settings > Picture. Smoother, with more delay. Applies to: Apple family 10 (M5), measured on M5 Pro only | 2x |
| **HDR** | F10 > HDR page: on or off, brightness, dark areas and more, or `WINMAC_HDR=1` | off |
| **Mouse look** | Click the window to capture the mouse; **F6** or **Option+Esc** releases it. F10 > Mouse look speed | on |
| **Full statistics panel** | F10 > Stats, or **F11**. Frame times, what holds the rate back, processor, graphics, memory and loading. Its background, size and place can be changed there, size and place also with the mouse (F6 frees it) | off |
| **Frame-rate counter** | F10 > Stats > Small counter, or `WINMAC_METAL_FPS_OVERLAY=0` | on |
| **16 GB Macs** | `WINMAC_SET=16gb` before the launcher | Macs with 32 GB or less automatically give empty Metal heaps back past 45 % of memory (not a cap) |

Examples:

```bash
# Keep 16:9 in fullscreen and windowed mode (default)
WINMAC_METAL_ASPECT_16_9=1 tools/macos/repro-native.sh "/path/to/<title executable>.exe"

# Stretch the image to fill the entire window or screen
WINMAC_METAL_ASPECT_16_9=0 tools/macos/repro-native.sh "/path/to/<title executable>.exe"

# A 16 GB Mac:
WINMAC_SET=16gb tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

A `WINMAC_*` variable you set before a launcher wins over the launcher's default. Every F10 change is saved at once to `settings.ini` beside your saves and is read again at the next start; an option set there (not `default`) wins over its `WINMAC_*` variable, except `WINMAC_METALFX_FG`, `WINMAC_METALFX_FG_FACTOR`, `WINMAC_METALFX_FG_TARGET`, `WINMAC_METALFX_FG_CLEAN` and the screen effect switches (`WINMAC_VIGNETTE`, `WINMAC_DARK_EDGES`, `WINMAC_DEPTH_OF_FIELD`, `WINMAC_HEAT_HAZE`, `WINMAC_AIM_VIGNETTE`), which win when you set them.

## Lighting modes

**Hardware ray tracing with balanced rendering.** Replace the example path with the executable from your own copy.

```bash
RAYS=1 WINMAC_UPSCALER_MODE=balanced tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

This keeps 1920×1080 output and renders at 1120×624 internally. Fine details can look softer. Set `WINMAC_UPSCALER_MODE=quality` to restore the game’s render size.

The native Metal launchers take the lighting from `RAYS`, set in front of the command. Each line runs as written; put the path of your own copy's executable in place of `/path/to/<title executable>.exe`.

| Lighting | Command |
|---|---|
| **Stand-in lighting** (the default): the title's translated shaders with an even fill light in place of its rays; flat, above all at night | `tools/macos/repro-native.sh "/path/to/<title executable>.exe"` |
| **The title's own ray-traced lighting from its own programs** (`RAYS=compute`): lamps, headlamps and windows light their surroundings, with shadows and reflections. The title's structure builder and ray programs run as translated compute. No extra files are required | `RAYS=compute tools/macos/repro-native.sh "/path/to/<title executable>.exe"` |
| **Metal hardware ray tracing** (`RAYS=1`) translates the title's own ray programs to Metal ray queries over Metal acceleration structures. No shader files are needed. The first launch compiles shaders and may show missing effects. | `RAYS=1 tools/macos/repro-native.sh "/path/to/<title executable>.exe"` |
| **Experimental hybrid tracing** (`RAYS=hybrid`) runs one screen-probe pass in compute and keeps the remaining hardware replacements. It pays for both structure builders. | `RAYS=hybrid tools/macos/repro-native.sh "/path/to/<title executable>.exe"` |
| The stand-in lighting even with replacements in place | `RAYS=0 tools/macos/repro-native.sh "/path/to/<title executable>.exe"` |

**Hardware rays.** Run `RAYS=1` on the native Metal backend. Allow shader preparation to finish before measuring. The title's ray programs trace by their own translation (`WINMAC_RAY_QUERIES`, [tuning](docs/tuning.md)); the Series S profile is covered, the Series X profile only in part. To use replacement shaders of your own, give their folder: `WINMAC_SHADERS_DIR=/path/to/folder`, then run `tools/macos/winmac.sh --version` to compile them ([format](shaders/replace/README.md)). A folder given also selects hardware rays without `RAYS=1`.

**Your own shaders.** WinMac ships no title shaders. `WINMAC_SHADERS_DIR=/path/to/folder` gives a folder of [replacement shaders](shaders/replace/README.md) of your own: the build compiles it, `RAYS=1` takes its tracing replacements and `RAYS=compute` its eight compute helpers, where it has them.

```bash
WINMAC_SHADERS_DIR=/path/to/folder tools/macos/winmac.sh --version
WINMAC_SHADERS_DIR=/path/to/folder RAYS=compute tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

The build compiles your folder's sources. Set `WINMAC_COMPUTE_PACK=0` to compare with the translated shaders. An explicit `WINMAC_SHADER_REPLACE` list takes precedence. Both runs use `WINMAC_BVH_BRANCH=3` by default. Set it to `2` to restore the previous box test. See [tuning](docs/tuning.md) for profiling instructions.

In one nighttime comparison on a 24 GB M5 Pro at 1920×1080 output with frame generation off, the seven replaced passes visible in both timing windows took 1.71 ms per frame with the pack off and 1.18 ms with it on. Rendered FPS went from 18.88 to 19.25. A single comparison cannot establish a consistent FPS gain. The replacements measured here are no longer in the repository.

To keep a log in `bench-logs/<name>.log`, the same `RAYS` goes in front of `play-logged.sh`:

```bash
RAYS=compute WINMAC_GAME_EXE="/path/to/<title executable>.exe" tools/macos/play-logged.sh compute1
```

**Default resolution.** Series S outputs 1920×1080. On the supported build, the Mac launchers default to [Balanced (58%)](docs/tuning.md#balanced-rendering) in every lighting mode. At 1080p, MetalFX temporal scales 1120×624 up to the output size. Choose Quality for 1280×720 internal rendering. Other executable builds keep their original render size.

**FSR 4 (optional).** In WinMac.app, **Setup → FSR 4 upscaler → Install FSR 4** sets up AMD's FSR 4 upscaler through a community Metal port (about a minute, a 31 MB download); **Skip for now** puts it off, and the same panel installs it later. From a terminal, `sh tools/macos/fsr4/install.sh` does the same. It keeps thin things such as overhead wires whole while the camera moves, where MetalFX temporal breaks them into dashes. Once installed, WinMac.app uses FSR 4 Lite by default on every Apple Silicon Mac (**Settings → Upscaler** lists the other FSR 4 models, two of them on the port's cheaper, lossy reduced grid, and MetalFX). M1 to M4 run slower kernels, so it costs more GPU time there than on M5: choose MetalFX temporal on that menu if the frame rate matters more. If FSR 4 cannot start, MetalFX temporal upscales. On the command line `WINMAC_FSR4=1` in front of a launcher turns it on. It works with frame generation and needs 1920×1080 output. See [tools/macos/fsr4/README.md](tools/macos/fsr4/README.md).

`WINMAC_OUTPUT=<width>x<height>` sets another output size, one of the title's display modes (1280x720, 1664x936 or 1920x1080 on the Series S profile, or the 16:10 sizes [below](#a-macbook-screen-with-no-black-bars-and-series-x-defaults-v014)), and the render size follows it (736×416 at 1280×720 with Balanced). It changes the title's code at load, at places built in for the supported build or named by a title profile's `[resolution]` ([docs/tuning.md](docs/tuning.md#output-size-winmac_output)); every place is compared first, so another build keeps its own size (`resolution not applied`). The first starts at a new size translate shaders again (here about 4,200 programs over two starts; the first of them stopped by itself once, the title's own hang check, so start it again).

```bash
RAYS=compute WINMAC_OUTPUT=1280x720 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

Frame generation is the F10 menu's row (MetalFX, macOS 26 or newer); `WINMAC_METALFX_FG=0` in front of a launcher turns it off, whatever that row says.

**AMD Redstone (recommended on an M3 or newer with Native ARM64 Wine).** AMD's network makes the generated frames there, on the Neural Engine; everywhere else, and until it is installed, MetalFX does. WinMac does not contain AMD's files. In WinMac.app, **Setup → AMD Redstone** installs it (a 37 MB download from AMD, after a question; it needs Apple's command line tools), and **Settings → Picture → Frame generation** chooses between the two. **Frame multiplier** there shows 2× (default), 3× or 4× (both experimental). MetalFX steps in where AMD Redstone cannot. Played on an M5 Pro only so far ([docs/tuning.md](docs/tuning.md)).

**Compute lighting** changes translation settings and may trigger a separate shader preparation pass.

### Which to choose

On **Settings → Lighting**, choose **No rays** for the highest expected frame rate at a given resolution. **Hardware rays** is the recommended speed option for ray tracing on supported GPUs. The launcher sets `RAYS=1 RAYS_PLUS=1` and uses the local replacement pack, ignoring conflicting shader list, folder and tracing overrides for this mode. **Compute rays** is the slower fallback without hardware ray queries. **Hybrid** is experimental. **Automatic** follows the launch scripts, normally fill lighting. Actual speeds vary by Mac and scene. The table below has no matched hardware measurement.

| You want | Use | Output (rendered) | Measured |
|---|---|---|---|
| **Balanced hardware rays at 1080p** | `RAYS=1 WINMAC_UPSCALER_MODE=balanced tools/macos/repro-native.sh "/path/to/<title executable>.exe"` | 1920×1080 (1120×624) | — |
| **Highest measured ray-traced FPS at 720p output** | `RAYS=compute WINMAC_OUTPUT=1280x720 WINMAC_UPSCALER_MODE=quality tools/macos/repro-native.sh "/path/to/<title executable>.exe"` | 1280x720 (853x480) | 24.5 fps (lowest 5 s window 24.1), GPU 40 ms a frame |
| **Ray-traced lighting, sharper**: `RAYS=compute` at the title's size | `RAYS=compute WINMAC_UPSCALER_MODE=quality tools/macos/repro-native.sh "/path/to/<title executable>.exe"` | 1920x1080 (1280x720) | 18.5 fps (lowest 16.2), GPU 53 ms |
| **Higher resolution and frame rate, no ray tracing**: the title's size + the stand-in lighting | `WINMAC_UPSCALER_MODE=quality tools/macos/repro-native.sh "/path/to/<title executable>.exe"` | 1920x1080 (1280x720) | 22.7 fps (lowest 21.0), GPU 42 ms |
| Metal hardware ray tracing | `RAYS=1 WINMAC_UPSCALER_MODE=quality tools/macos/repro-native.sh "/path/to/<title executable>.exe"` | 1920x1080 (1280x720) | — |

Frame generation (on by default, macOS 26) doubles the frames shown in every mode. The compute and stand-in measurements used a 24 GB M5 Pro, a stationary nighttime scene and frame generation off. They cover seconds 70–105 across three runs each at 1920×1080 and two warm runs at 1280×720. `RAYS=compute` is not yet tried driving, by day, indoors, in long sessions, with the Series X profile or measured with frame generation on.

---

## Known issues and fixes

Each entry says which Macs it applies to, by chip and Apple GPU family: M1 is family 7, M2 is family 8, M3 and M4 are family 9, M5 is family 10. `sysctl -n machdep.cpu.brand_string` prints your chip. A fix marked for another family may only cost you frame rate.

**If an AI agent is setting WinMac up for you:** it must read this section, find your chip, and tell you which entries apply to your Mac before the first start.

### Ray-traced light gone after a GPU error

**Applies to every Apple family with `RAYS=1`, tested on family 10 (M5 Pro) only, with made-up errors.** The ray scene is built on a GPU queue of its own (`WINMAC_MTL4_RT_QUEUE`). If the GPU loses one of these builds, rays hit nothing until you start the game again, because a ray in a half-built scene can hang the GPU. The log says `mtl4 ray queue given up`. Start the game again. If it comes back, set `WINMAC_MTL4_RT_QUEUE=0`: the scene is then built between the other passes, as before.

On Apple family 9 (M3, M4) three more guards are on with `RAYS=1`: `WINMAC_MTL4_TURNS=2`, `WINMAC_MTL4_RAY_START=6` and `WINMAC_MTL4_RAY_START_AFTER_ERROR=8`. They only make the GPU wait, and nobody has yet shown on these chips that they help. Set the first two to `0` if you never see a GPU error and want the time back.

### Deep shadows at low sun with ray tracing off

Applies to Apple family 7, measured on M1 Max only. With Metal, `RAYS=0` and
`WINMAC_AMBIENT=estimate`, try `WINMAC_AMBIENT_ADAPTIVE=1` to lift daylight
shadows. This experiment uses distant surfaces in the upper half of the view
to limit extra sky light in rooms. Looking at a nearby wall can reduce the
effect outdoors. Large windows can admit too much light. Unset it to restore
the usual lighting.

### Long frames while driving on a base M5

**Applies to** Macs with few fast cores. Measured on Apple family 10, a base M5 MacBook Air (4 fast cores, 16 GB) only.

While the city streams in, the game's job threads take the fast cores, and the threads every frame passes through wait for one. `WINMAC_THREAD_ORDER=1` runs the job threads below them. It is off by default. In drives through the city at the same scene load, 0.3 to 0.4 % of the frames took over 60 ms instead of 6 to 12 %, and the mean frame took 38 ms instead of 41 to 45. Standing still it made no clear difference there. Sound kept its full rate.

An M4 Max with many fast cores gained nothing clear. On an M1 Pro the game froze once in its one run with the switch on; whether the switch caused it is not known. Set it back to `0` if that happens.

### Uneven motion with MetalFX frame generation at low frame rates

With the rebuilt audio driver, `WINMAC_AUDIO_SHARED_CLOCK=1` keeps shared playback
from changing the hardware buffer size when the client and device sample rates
differ. This leaves the timer and cushion unchanged, so an overloaded device
can still underrun. Leave it unset for the original behavior. Playback and impact on frame times
still need in-game verification.
**Applies to:** native ARM64 Wine on Apple family 9. Tested offline on M4 Pro only.
**Applies to Apple family 7, measured on M1 Max only.** On the built-in 120 Hz screen at about 16 rendered FPS, try `WINMAC_METALFX_FG_SPACING=1` (#197). In a stationary scene the generated image appeared closer to halfway between the rendered images. Rendered FPS stayed near 16. The longer hold can increase input latency and make interpolation artifacts easier to see. Set it back to `0` if that happens. See [frame pacing diagnostics](docs/tuning.md#metal-frame-pacing-diagnostics) to check both display gaps.

### Rippling controller speaker over Bluetooth

**Applies to Apple family 10 (M5), measured on M5 Pro only.** macOS can keep a DualSense in a Bluetooth mode that is too slow for its speaker sound. On M5 WinMac then changes to shorter sound frames by itself. If the speaker ripples on another Mac, try `WINMAC_DUALSENSE_BT_SHORT=1`; it is not measured there. The detailed grip effects pause while the speaker plays. Play in full screen, so that macOS turns on Game Mode. See [Bluetooth audio](docs/dualsense.md#bluetooth-audio).

### Stretched startup videos on 16:10 and ultrawide screens

**Applies to** native Metal with a non-16:9 output (#491). Reported on M5 (Apple family 10). Tested on M1 Max (Apple family 7) only.

Set `WINMAC_VIDEO_ASPECT=1` to centre the startup videos in their original 16:9 shape. The bars are above and below on a 16:10 screen and on the sides on an ultrawide screen. The setting is off by default. Set it to `0` to restore the original stretch.

The [Skip intro](docs/tuning.md#1-pick-a-launcher) option can also skip the opening movie. Tested on Apple family 10 (base M5) only.

### HUD flicker with HDR10 and frame generation

**Applies to: Apple families 9 and 10 (M3, M4, M5), measured on M5 Pro and M3 Max only.** On the Metal 4 presenter the last HDR10 draw can already contain the HUD. When it moves with the background in generated frames, the HUD flickers. Fixed by default since 26 Dec 2026 (`WINMAC_METALFX_FG_SCENE`, on with HDR). It separates the scene before the HUD blend and checks fast road edges, shadows and windshield reflections against both rendered pictures. It needs extra GPU work and a coverage texture. `WINMAC_METALFX_FG_SCENE=0` goes back. See [tuning](docs/tuning.md#hdr10-with-a-separate-hud).

### Shadows that jump, square edges and HUD movement with frame generation

These corrections apply to Apple families 9 and 10 (M3, M4, M5) with Metal 4. They were measured on the base M5 only.

With frame generation on, `WINMAC_METALFX_FG_SETTLE=1` is the default. In SDR the bridge checks both real frames for the narrow shadow under a car, even when the road moves much faster than the car on screen. It also checks which surfaces are visible around a character and how to fill the screen edges during a turn. On a separate RGBA8 HUD, the bridge moves matched icons halfway between their two positions and keeps fixed text in place.

Lane markings can still break up, especially at speed. Overlapping icons may still move at the game's rate. The extra HUD buffers use about 65 MiB at 3840×2160. Use `WINMAC_METALFX_FG_SETTLE=0` to turn off these checks and return to the older projection path. See [Projected frames](docs/tuning.md#projected-frames) for the startup messages, GPU cost and test commands.

### Audio breaks up when playback restarts
### Coloured speckles on water, and fringes on edges in dark scenes

**Applies to:** seen on Apple family 10 (M5 Air, M5 Pro, M5 Max, with temporal upscaling) and on an M6; other families are not measured.

Two different things look alike here:

- **Specks, black blocks or holes on water**, next to anything standing in front of it (a shoreline, a pole, a figure), by day or night. Fixed by default since 21 Dec 2026 (`WINMAC_WATER_FIX`, #469). `WINMAC_WATER_FIX=0` brings the old picture back, for comparing.
- **Green or magenta fringes on object edges in dark scenes** that move with the camera (#356). Set `WINMAC_METALFX_TEMPORAL_CLAMP=1` (**WinMac.app:** under **All switches**, type the name as a custom switch; **command line:** in front of the launcher). It is off by default. Testers report it removes the fringes with MetalFX temporal; with FSR 4 it is not confirmed yet.

### Dots in trees and other things that fade in and out

**Applies to:** every Apple family with MetalFX temporal on the Metal 4 path. Measured on an M5 Pro (family 10) only.

The title fades trees and other things in and out as a pattern of dots and counts on its own temporal filter to blend them. MetalFX leaves the dots visible, most of all while driving or in fast turns. Set `WINMAC_METALFX_UNDITHER=1` (**WinMac.app:** **All switches**, *Blend fading dots*; **command line:** in front of the launcher). It costs under 0.2 ms a frame at 1728x972. Off by default.

If fast motion still looks grainy, add `WINMAC_METALFX_FAST=1` (*Less grain in fast motion*; needs `WINMAC_METALFX_CALM` and `WINMAC_METALFX_RIM` above 0). It leaves what moves fast unsharpened and a little softer.

### White haze from the top of the picture in indoor cutscenes (v0.1.15 and older)

**Applies to:** every Apple family, wherever the game puts black bars above and below the picture: in cutscenes, and when its own camera takes over after you stand still for a minute. The fix was checked on Apple families 9 (M4 Pro) and 10 (M5 Pro) only.

A soft white light came down from under the top bar, mostly on the right, and covered faces and walls (#385, #481). WinMac kept the black bars from writing their depth, so the fog behind them was worked out as open sky. The bars write it again by default. On an older version set `WINMAC_NO_DEPTH_WRITE=0` (**WinMac.app:** under **All switches**, type the name as a custom switch; **command line:** in front of the launcher).

### Black squares at lamps by night, and small lamps that give no light

**Applies to:** every Apple family, as none has conservative rasterization. Played on an M5 Pro (family 10) and an M3 Max (family 9) only.

Lamps lose their light in whole squares of the picture, which come and go as you move past, mostly at the foot of buildings; small and distant lamps may stay dark. `WINMAC_GRID_CORNERS=1`, on by default on every family, is meant to light those squares (not yet played on any); it can still miss a lamp smaller than such a square. If you see them all the same, set `WINMAC_CONSERVATIVE_GRID=1` (**WinMac.app:** under **All switches**, type the name as a custom switch; **command line:** in front of the launcher). It is on by default on Apple family 9 (M3, M4) and off on the others, and cost about 1 fps on one drive by day on the M5 Pro (35.1 to 34.0, one start each).

### Teeth on steep edges in the sun, and dots in soft shadows

**Applies to:** every Apple family. Corrected by default on Apple family 10 (M5, M6), measured on an M5 Pro only; M1 to M4 (families 7 to 9) are not measured and keep it off.

The title works out the sun's shadow for every other pixel and copies it to the one beside, so the corner of a post gets a row lit and a row dark. `WINMAC_FULL_SUN_SHADOWS=1` works it out for every pixel (**WinMac.app:** **All switches**, *Full detail sun shadows*; **command line:** in front of the launcher). On the M5 Pro it cost up to 0.9 ms a frame on a sunny deck and nothing that could be seen in a busy street. The PS5 Pro look turns it on for every Mac. `WINMAC_FULL_SUN_SHADOWS=0` turns it off.

### Faster defaults from 20 Dec 2026: what to switch off if something breaks

**Applies to:** every Apple family. Measured on family 10 (M5) and family 9 (M4 Max); families 7 and 8 (M1, M2) are not measured yet.

`main` turns on the faster shader translation, the Metal 4 command queue and pipeline compiler, and the barrier changes of #381 on every Mac (about 4 fps more on an M5 Pro at 1080p). The first start after updating prepares every shader again, which takes several minutes.

If you see new GPU errors, crashes at start, flickering or wrong colours, add these switches one group at a time (**WinMac.app:** under **All switches**; **command line:** in front of the launcher) and tell us which group fixed it:

- Freezes of about 4 seconds with FSR 4 (#452): from v0.1.14 FSR 4 is encoded in line on the Metal 4 command queue, which removes the hand-off that stalled (measured on Apple family 10, M5 Pro: 40,499 frames without one; not yet confirmed on the 16 GB Mac it was reported on). If freezes come back, set `WINMAC_METAL4_CMD=0`. On v0.1.13 set `WINMAC_METAL4_CMD=0`, or choose MetalFX temporal.
- Far trees and buildings blinking for a frame, which came back with these defaults (v0.1.13): fixed in v0.1.14, where indirect compute dispatches go through the clamp again (seen and checked on Apple family 10, M5 Pro, only). On v0.1.13 set `WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=0`. After v0.1.21 Apple family 10 (M5, M6) runs them directly again in another way (`5`), which did not blink in play on an M5 Pro; if you see it, set `0`. The **M4 Max Series X RT** preset still sets it to 1.
- Black or flickering surfaces after a cutscene or a new area (from 21 Dec 2026 render targets the title gave up are released, so memory no longer climbs across scenes; played on Apple family 10, M5 Pro, only): `WINMAC_METAL_TARGET_EVICT_ANY=0`.
- Dark specks around tyres, under the bumper or where things touch the ground, with `RAYS=1`: set `WINMAC_CONES_SMOOTH=1`. Applies to: Apple family 10 (M5), measured on an M5 Pro only; untested on other chips.
- Dark lines or black blocks around overhead wires, or wires drawn in front of things that should hide them (from 21 Dec 2026 power lines are drawn again at full resolution after the upscale, so they are no longer thin and broken; played on Apple family 10, M5 Pro, only): `WINMAC_WIRE_OVERLAY=0`.
- HDR10 (opt-in from 22 Dec 2026: **WinMac.app → Settings → HDR (HDR10)**, the **HDR** page of the F10 menu, or `WINMAC_HDR=1`; played on Apple family 10, M5 Pro, only): on a screen with HDR headroom the game renders HDR10. Too dark or bright: change **HDR brightness** and **HDR dark areas** on the F10 menu's HDR page while you play ([how](docs/tuning.md#hdr-in-winmacapp-and-in-the-game)). If the picture stops at the start screen (seen once in two launches), turn it off.
- **macOS 26 only:** the game ends at the start with `0xc0000094` in the log (#484, #516). The Metal 4 pipeline compiler is off by default there now; on v0.1.12 to v0.1.15 set `WINMAC_METAL_MTL4_COMPILER=0`. If it still ends, also try `WINMAC_METALFX_FG=0`. Reported on Apple family 9 (M3 Max, M4) and confirmed by one M4 user; not reproduced on macOS 27.
- **M3 or M4 (Apple family 9) on v0.1.16:** GPU errors with `iogpu=3` in the log, freezes of the game or the whole Mac (#663). Set `WINMAC_MTL4_ALIAS_VISIBILITY=0 WINMAC_NATIVE_ATOMICS=0 WINMAC_METAL_BUF_HEAP_MB=256`, the values of v0.1.15; later versions set them on this family. One M4 Max had no GPU error with them in 3 minutes; the cause is not known. Far scenery can blink without the first: try `WINMAC_MTL4_ALIAS_VISIBILITY=encoder` (keeps intra-encoder compute alias barriers only; measured on an 18 GB M3 Pro only, 0 GPU errors across 6,744 day-and-night frames and no scenery blinking; not yet tested on M4) or `WINMAC_WAIT_FOR_CULL=1`.
- **After updating to v0.1.16**, "Prepare all pipelines" fails with `the library has ABI 38 and the caller 41`, or the game starts at a few fps with scrambled or missing parts while it makes thousands of pipelines (every Apple family, #664): quit the game, run `rm -f target/metal*/arm64-unix/winmac_metal.dylib` and then `./setup.sh` in the WinMac folder, and prepare all pipelines again. Later versions repair it by themselves.
- **M6:** freezes of 4 s again and again with FSR 4 (#517): `WINMAC_METAL_PRESENT_FILTER=linear`. Later versions set it on the M6. Seen on one 16 GB M6.
- Hair missing, or holes in leaves and fences, on M5 or later: `WINMAC_NATIVE_ATOMICS=0` (from 22 Dec 2026 they are drawn with the GPU's own 64-bit atomics, which ends the freezes of about 0.4 s when a crowd loads in; measured on Apple family 10, M5 Pro, only).
- Rooms or night scenes flooded with green light (#494): try `WINMAC_METAL_BOUNDS_FOR=1`, which gives two lighting programs their bounds checks back. Applies to: every Apple family. It is not the whole fix: of two sessions with it on Apple family 9 (M4 Pro, one tester), one had four short green flashes on the character, and in the other the picture slowly turned blue until a scene cut.
- M1 or M2 crashes or GPU faults: `WINMAC_METAL_BOUNDS=1`, then `WINMAC_METAL4_CMD=0 WINMAC_METAL_MTL4_COMPILER=0`.
- Flicker, missing shadows or reflections: `WINMAC_METAL_BARRIER_FILTER=0 WINMAC_METAL_SCOPED_BARRIERS=0 WINMAC_METAL_SERIAL_COMPUTE=1`.
- Wrong colours, black spots or NaN-looking pixels: `WINMAC_DXIL_FAST_MATH=0 WINMAC_FAST_LEGACY_MUL=0 WINMAC_FAST_MATH=0`.

### Full-width 16:10 output on a 16-inch MacBook Pro

**Measured on Apple family 10 (M5 Max) only.** In **Settings → Picture**, choose **Series X** to unlock **3456 × 2160**. [Render quality](docs/tuning.md#output-size-winmac_output) stays at your chosen setting.

### Capturing consecutive freezes (#535)

With `WINMAC_METAL_HITCH_MS` enabled on any Apple family, a second freeze can now produce
stack dumps even when the first freeze lowered the measured frame rate below 12 fps.
The observer captures at most two freezes per run, at five and ten seconds each.

### A MacBook screen with no black bars, and Series X defaults (v0.1.14)

**Applies to:** every Apple family. Played on family 10 (M5 Pro) only; not checked on families 7, 8 and 9.

- **16:10 output.** In **WinMac.app** choose **Output size → 1728 × 1080** (or `WINMAC_OUTPUT=1728x1080`): the picture fills a MacBook screen, with FSR 4 or MetalFX and frame generation as at 1920 × 1080. **2304 × 1440** gives a sharper picture on both console profiles; on Series S set **Render quality** to **44%** with it, which renders about as much as 1728 × 1080 does at Balanced. Loading-screen art is cut a little at the sides at these sizes. `WINMAC_UPSCALER=own` gives the title's own upscaler back (no FSR 4 or frame generation).
- **Series X profile.** Its menus and HUD are now the right size below 3840 × 2160 by default (`WINMAC_VIRTUAL_4K_UI=0` turns that off), and it takes MetalFX or FSR 4 with frame generation by default (`WINMAC_UPSCALER=own` turns that off). Series X is still heavy: about 24 to 27 fps at 2560 × 1440 on a 24 GB M5 Pro, close to that Mac's memory limit.
- **FSR 4 above 1920 × 1080** needs the FSR 4 Lite model's larger tier: install the FSR 4 component again (**Setup → FSR 4 upscaler**) if you installed it before v0.1.14. Until then MetalFX temporal upscales at those sizes. The full FSR 4 models run at 1920 × 1080 only.
- **Missing heads or faces right after shaders were prepared again** (#456): compute pipelines now get a wait allowance of their own.

### Solid power lines, and memory that stays down across scenes (v0.1.15)

**Applies to:** every Apple family. Played on family 10 (M5 Pro) only; not checked on families 7, 8 and 9.

- **Overhead wires.** Power lines were thin and broken (dotted against the sky) with MetalFX and FSR 4 alike: the title draws them with conservative rasterization, which Apple GPUs do not have. They are now drawn again at full output resolution right after the upscale, as solid, smooth lines that no longer flash or break up in motion (played on Apple family 9, M3 Max, and family 10, M5 Pro; if it costs too much GPU time on an older chip, `WINMAC_WIRE_OVERLAY_SMOOTH=0` draws them with fewer strokes). `WINMAC_WIRE_OVERLAY=0` turns it off.
- **Render targets after cutscenes and new areas** are released once the title gives them up, so memory no longer climbs from scene to scene. `WINMAC_METAL_TARGET_EVICT_ANY=0` turns it off.
- Fixes to Metal 4 residency, buffer overflows and releases, the texture census in the memory log, and opt-in memory switches (`WINMAC_DEPTH_TWIN_POOL`, `WINMAC_METAL_EVICT_IDLE_WRAPS`, `WINMAC_METAL_ASYNC_REAP`, see [docs/tuning.md](docs/tuning.md)).
- The bridges' interface changed (ABI 38): updating rebuilds them, as usual.

### Fewer freezes, faster shaders and cleaner generated frames (v0.1.16)

**Applies to:** every Apple family unless a line says otherwise. Played on family 10 (M5 Pro) only.

- **The first start prepares every shader again**, so it takes longer than usual. Updating also rebuilds the bridges (ABI 41) and brings Wine up to date with four new patches.
- **Faster shaders, same picture.** Apple families 7 (M1), 9 (M3, M4) and 10 (M5) run two extra cleanup passes by default. With `RAYS=0`, a base M1 (#667) and an M1 Max each gained about 3%. An M4 Max went from 34.2 to 36.3 fps. Set `WINMAC_SHADER_CLEAN_PASSES=31` to restore the earlier set. Changing passes translates shaders again on first use. With `RAYS=1` on family 10, ray structures are also updated in place (25.3 to 27.0 fps with both on an M5 Pro). Set `WINMAC_METAL_RT_TOP_REFIT=0` to turn off those updates.
- **Frame generation** tears far less under and behind a moving car and at poles. Apple family 10 (M5) only; `WINMAC_METALFX_FG_SETTLE=0` turns it off.
- **Black patches on faces and necks** with the Series X profile at 2304 × 1440 and Quality are gone: that size now renders at 1552 × 970.
- **Native ARM64 setup** no longer stops with `Undefined symbols: _thread_set_x86_64_compat` where Xcode's SDK lacks that function (#649). Checked by linking only, not with the Xcode version it was reported on. Run the ARM64 setup again after updating.

### Video freezes while audio continues after GPU hangs

Applies to all Apple families using the Metal 3 presentation path. Observed on M4 Pro only.
If the log shows repeated GPU hangs followed by rejected submissions, close the game and restart it.
Unsaved progress may be lost. For diagnosis, set `WINMAC_METAL_ERROR_ENCODERS=1` to log compute
pipeline identities (more logging and encoder tracking). With `WINMAC_METAL_REVOKE_GUARD=1` a
Metal access revocation on the presentation buffer stops further presentation attempts and frame
counting. The game can still accept input with a frozen picture. This cannot restore GPU access
or prevent the initial hang.

### The game closes at the start on M1 and M2 (v0.1.10)

**Applies to:** Apple families 7 and 8 (M1 and M2, every variant), on v0.1.10 only. Families 9 and 10 (M3, M4, M5) are not affected.

After shader preparation the game closes, and the log ends with:

```
failed assertion `Texture Descriptor Validation
This device does not support ulong texture atomics, so MTLPixelFormatRG32Uint cannot be used with texture atomics
```

v0.1.10 asked Metal for a texture feature that M1 and M2 do not have, in the path that lets the title's render targets share GPU memory. It is fixed on `main` (#267; reports #298 and #362) and in every release after v0.1.10. In a source checkout, update with `git pull` and run `./setup.sh` again. The guard was confirmed in the game on M1 Max; no M2 has reported yet.

If you stay on v0.1.10, turn that sharing off. It uses about 1 GiB more GPU memory, so keep `WINMAC_SET=16gb` on a 16 GB Mac:

- **WinMac.app:** under **All switches**, add the switch `WINMAC_METAL_ALIAS_SHARE` with the value `0`.
- **Command line:** put `WINMAC_METAL_ALIAS_SHARE=0` in front of the launcher:

  ```bash
  WINMAC_METAL_ALIAS_SHARE=0 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
  ```

Take the switch out again once you have updated.

### Testing a freeze followed by a watchdog exit (#535)

**Applies to:** native ARM64 Wine with msync, tested offline on Apple family 9 (M4 Pro) only.

The ARM64 driver now checks that an event-driven stream has a timer before reporting
startup success. If timer creation fails, the client receives a device error and can
retry instead of waiting for an event with no source. Polling streams skip the timer.
This startup check applies to all ARM64 families. Only M4 Pro has offline test coverage.
It does not change audio timing or prove that timer creation failed during a freeze.

After rebuilding native ARM64 Wine, `WINMAC_MSYNC_RECHECK=1` makes infinite single-object
waits check their shared state every 250 ms. This can recover a missed wake if the object
became ready. It cannot recover a signal that was never sent. It adds up to four periodic
wakeups per second per blocked thread. Remove the switch for the original behavior.
Leave the watchdog enabled. The cause of the missing progress remains under investigation.

### Distant trees and buildings blink in and out

**Applies to:** Apple family 9 (reported on M3 Max and M4 Max). On family 10 (M5 Pro) the fix lowers the frame rate.

On some Macs (reported on M3 Max and M4 Max), far trees, forests and buildings vanish or appear for a single frame, about once a second, also when the camera is still. The fix is off by default because it lowers the frame rate on other Macs. Turn it on in one of these ways:

- **WinMac.app:** **World detail → Scenery flicker fix → On**.
- **Command line:** put `WINMAC_WAIT_FOR_CULL=1` in front of the launcher:

  ```bash
  WINMAC_WAIT_FOR_CULL=1 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
  ```

- **v0.1.8 and older**, which do not have that switch: use `WINMAC_DRAIN_BEFORE=4fb41636` in the same place. It does the same thing.
- **To try instead, without the wait for the GPU:** `WINMAC_MTL4_ALIAS_VISIBILITY=0 WINMAC_MTL4_ALIAS_BEFORE=1` in the same place. Measured on one M3 and one M5 Max only ([what it does](docs/tuning.md)). On M3 and M4 (Apple family 9) it can freeze the GPU: see the next entry.

What it costs: nothing measurable on an M3 Max (24.1 fps with it, 21 to 26 fps without). On a 24 GB M5 Pro with hardware rays, FSR 4 and frame generation at 1920x1080, it took the game from 25.1 fps to between 20.7 and 22.1 fps. If you do not see the blinking, leave it off.

### GPU freezes on M3 and M4 with the alias switches

**Applies to:** Apple family 9 (M3, M4).

`WINMAC_MTL4_ALIAS_VISIBILITY=1`, `WINMAC_MTL4_ALIAS_VISIBILITY=encoder` and `WINMAC_MTL4_ALIAS_BEFORE=1` stop far scenery from blinking, but each of them was followed by GPU errors or a freeze on some of these Macs (#241, #663). They ran well on others. All are off there by default. If you set one of them yourself and the game freezes or the log shows GPU errors, take it out again and use the **Scenery flicker fix** above.

### Sustained GPU load below 30 rendered fps

**Applies to Apple family 10, measured on M5 Pro only.** Other chips are untested.

For testing at 1920×1080 with balanced scaling, `WINMAC_FRAME_BUDGET=adaptive` lets the title change the internal size after sustained GPU load. Output and lighting stay the same. The smaller image is softer, and each switch stutters for about a quarter of a second while the title rebuilds targets. This experiment is off by default. Remove the variable to return to fixed scaling or use `WINMAC_FRAME_BUDGET=observe` for timing alone. See the [measurements and limitations](docs/metal-frame-budget.md).

### Thrown out of the water at Kelly River (#468)

**Applies to:** every chip. Seen on Apple family 10 (M5 Pro) and family 7 (M1 Max); on both the fix below was checked in the game.

Rivers and pools pushed everything in them one way, because the game read five water textures that never reached its memory. They are copied back now, by default. `WINMAC_WATER_XOR=0` goes back to the old behaviour, to compare the frame rate or if water looks wrong.

This is about water physics, not speckles or black squares. It applies to both Metal and D3D12. If you override `WINMAC_TEXTURE_BACK`, name the river and pool kinds too (`256x256f41,256x256f61,64x64f50,2048x128f62,4096x64f62,4096x64f57`).

### Black squares on water, or nearby foliage popping in and out

**Applies to:** measured on Apple family 10 (M5 Pro, 24 GB) only; other families are not tested.

With `WINMAC_METAL_CANONICAL_SPANS=1`, open water showed sharp black squares for a frame at a time, so the launchers leave that switch off. It was added to stop nearby foliage and geometry popping in and out. If you see that popping and no squares on water, put `WINMAC_METAL_CANONICAL_SPANS=1` in front of the launcher; if the squares appear, take it out again.

More symptoms and the switches for them: [tuning guide, "When something is wrong"](docs/tuning.md#8-when-something-is-wrong).

---

## Testing it yourself

Every command runs from the WinMac folder. Put your game's executable in a variable once (a macOS path; the launchers turn it into Wine's `Z:` path):

```bash
export GAME="/path/to/<title executable>.exe"
```

**1. Build and the tests.** The first command runs the platform-neutral tests on the Mac; the second builds for Windows and runs the tests of the app, the loader, the title tables and the profile reader under Wine; the third checks that nothing from the game is in the tree.

```bash
cargo test -p winmac-core -p winmac-loader -p winmac-game
```
```bash
tools/macos/test-wine.sh -p winmac -p winmac-loader -p winmac-game -p winmac-core
```
```bash
cargo xtask policy
```

**2. A load-only check (no game code runs).** `winmac run` without `--execute` maps the executable, places every patch that is switched on, prints one line for each and stops. Each line ends with `built in` (the table WinMac carries) or `from the profile`; a patch that does not find the bytes it expects says so and changes nothing.

```bash
WINMAC_GUARD_LOOKUP=1 WINMAC_MAPDATA_BUDGET=40 WINMAC_TIME_STEP_MAX=0.25 WINMAC_NO_HANG_WATCHDOG=1 WINMAC_OUTPUT=1280x720 tools/macos/winmac.sh run "$GAME" --console series-s
```

The same with your title profile (any path outside this repository), and with profiles turned off:

```bash
WINMAC_TITLE_PROFILE="/path/to/profile.toml" WINMAC_GUARD_LOOKUP=1 WINMAC_OUTPUT=1280x720 tools/macos/winmac.sh run "$GAME" --console series-s
```
```bash
WINMAC_TITLE_PROFILE=0 WINMAC_GUARD_LOOKUP=1 WINMAC_OUTPUT=1280x720 tools/macos/winmac.sh run "$GAME" --console series-s
```

The first line, `title profile`, says which profile was read and whether its BLAKE3 matches your executable (`none` and `not used: ...` say why not).

**3. Play, one command per lighting mode** (see [Lighting modes](#lighting-modes)). The patches the launcher turns on (the pager arena, mips on the card, 8 recording threads, the lookup guard, ...) take their tables as above.

| What | Command |
|---|---|
| The defaults: stand-in lighting, the title's size | `tools/macos/repro-native.sh "$GAME"` |
| Balanced hardware ray tracing | `RAYS=1 WINMAC_UPSCALER_MODE=balanced tools/macos/repro-native.sh "$GAME"` |
| Ray-traced lighting from the title's own programs | `RAYS=compute tools/macos/repro-native.sh "$GAME"` |
| The same at 1280x720 output (the fastest ray-traced setup) | `RAYS=compute WINMAC_OUTPUT=1280x720 tools/macos/repro-native.sh "$GAME"` |
| With your title profile in place of the built-in tables | `WINMAC_TITLE_PROFILE="/path/to/profile.toml" tools/macos/repro-native.sh "$GAME"` |
| With the built-in tables only (a profile in `<data_dir>/profiles/` ignored) | `WINMAC_TITLE_PROFILE=0 tools/macos/repro-native.sh "$GAME"` |

A new output size or lighting mode may trigger shader preparation before play.

**4. A logged run and its score.** The run's log goes to `bench-logs/<name>.log` (git-ignored); the score is the frame rate of its 5-second windows (minimum, low percentiles, median, mean, and the share at 20, 25 and 30 fps), and the start-up lines say which patch was placed and from where.

```bash
WINMAC_GAME_EXE="$GAME" tools/macos/play-logged.sh mytest
```
```bash
tools/macos/score-bench.sh bench-logs/mytest.log
```
```bash
grep -E "^(title profile|shader names|hang watchdog|heap reports|lookup guard|map budget|mips on card|pager arena|stream budget|time step|resolution)|recording threads" bench-logs/mytest.log
```

**5. An A/B of two settings**, for example your profile against the built-in tables, or the two ray-traced setups. Stand still (or drive the same street in the same vehicle) in both, with nothing else running on the Mac:

```bash
WINMAC_TITLE_PROFILE="/path/to/profile.toml" WINMAC_GAME_EXE="$GAME" tools/macos/play-logged.sh ab-profile
```
```bash
WINMAC_TITLE_PROFILE=0 WINMAC_GAME_EXE="$GAME" tools/macos/play-logged.sh ab-builtin
```
```bash
tools/macos/score-bench.sh bench-logs/ab-profile.log bench-logs/ab-builtin.log
```

---

## Controls (PC layout, the default)

W A S D move, mouse looks, left / right button shoot / aim, 1 to 8 pick from the weapon wheel, W / S drive. The full table and `controls.ini` are in [docs/macos.md](docs/macos.md#controls). F10 opens the settings menu.

Open **WinMac.app → Controls → View and edit…** to change keyboard, mouse and controller buttons. Save and restart the game. WASD drives while the arrow keys navigate the phone. Backspace sends B during gameplay and in menus. F6 or Option+Esc releases the mouse.

For the controls from before PR #21, select **Controls → Control layout → Xbox (pre-PR #21)** or set `WINMAC_KEYMAP=xbox`. This restores Xbox prompts, the fixed key layout, stick-based mouse look and F8 for mouse release. The separate Legacy layout remains available.

Pair a DualSense, DualShock 4, Xbox or other SDL-compatible pad with macOS. Select **Controls → Button prompts** for PlayStation, Xbox or Nintendo icons. See [Game controllers](docs/macos.md#game-controllers) for setup and troubleshooting.

On Metal, open **Controls** and choose **Configure…** next to **DualSense** under **Control layout**
for [native DualSense input and feedback](docs/dualsense.md) over USB or Bluetooth.
The experimental controller speaker and audio-based grip effects work over both.

---

## Repository layout

| Path | What it is |
|---|---|
| `apps/winmac` | The `winmac.exe` program: commands and the run loop |
| `crates/winmac-loader` | Maps and patches the title's image and starts it |
| `crates/winmac-hle` | The console runtime: system library stand-ins, input, memory, the settings file |
| `crates/winmac-gpu` | D3D12.X to PC D3D12, and the native Metal backend in `src/metal/` |
| `crates/winmac-shader` | The shader recompiler (console GPU shaders to DXIL and Metal) |
| `crates/winmac-formats` | Texture layouts and codecs |
| `crates/winmac-game` | Build identification, hooks and shader-pack formats |
| `crates/winmac-metal-host`, `crates/winmac-metal-proto` | The macOS side of the Metal bridge and its protocol |
| `shaders/replace` | The replacement shader format and the heap layout include. No title shaders |
| `tools/macos` | Setup, the Wine build and its patches, launchers, `metal-bridge.sh`, the test runner |

## Development

```bash
cargo test --workspace
tools/macos/test-wine.sh --workspace   # GPU tests, under Wine
```

One fix per commit, and new behaviour behind a `WINMAC_*` switch. See [DEVELOPING.md](DEVELOPING.md).

## Licence

GPL-3.0-or-later. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

**Using WinMac's code in your project?** You are welcome to, under the same licence and with credit. The credit is a condition of the licence ([NOTICE](NOTICE), GPL section 7 b), for forks, single functions and ported code alike. Put these two lines in your NOTICE or README:

```text
Contains code from WinMac by sahib453 and the WinMac contributors
https://github.com/sahib453/WinMac
```

Porting more than once? Please name the commit each time, too: `Ported from sahib453/WinMac, commit <id>`. If WinMac only gave you an idea, a mention is not required, but appreciated.
