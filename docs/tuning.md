# Tuning guide

How to set WinMac up for your Mac before the first start, and what to change while you play. Every setting has a working default; this page says what each one trades.

Three places hold settings, and the higher one wins:

1. **Environment variables** you put in front of a launcher (`WINMAC_*`, `RAYS`). They win over everything.
2. **The F10 menu** and its file, **`settings.ini`**, beside your saves.
3. **The launcher's defaults** (`tools/macos/play-main-mac.sh`, `tools/macos/rays.sh`, `tools/macos/repro-native.sh`).

```bash
# A variable before the launcher applies to that run only:
WINMAC_METAL_PRESENT_FILTER=linear tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

---

## 1. Pick a launcher

| Launcher | Use it for |
|---|---|
| `tools/macos/repro-native.sh <exe>` | **Recommended.** Native Metal backend, Series S profile, the title's own output size (the stand-in lighting unless `RAYS` says otherwise, see section 3) |
| `WINMAC_GAME_EXE=<exe> tools/macos/play-logged.sh <name>` | The same, with the session's log kept in `bench-logs/<name>.log` (frames over 100 ms are noted) |
| `tools/macos/play-main-mac.sh <exe>` | Apple's D3DMetal path. No Metal ray tracing |

`WINMAC_CONSOLE=series-x` plays the Series X profile (more memory and GPU load; Series S is the measured one).

The launchers press Enter on the first screens (20, 30 and 40 s in) so a start reaches the menu by itself. `WINMAC_KEYS=` (empty) turns that off.

---

## 2. The F10 settings menu

Press **F10** (fn+F10 on a Mac keyboard), or a pad's **View and Menu buttons together**. Arrows or the d-pad move, Enter or A changes a value, Esc or B goes back, Tab or the shoulders change the page. While the menu is open the game gets no input.

Each change takes effect at once and is written at once to `settings.ini`. `default` leaves what the launcher sets. The menu holds WinMac's own options only; the title's own settings stay the title's.

### Picture page

| Option | Values | Notes |
|---|---|---|
| Upscaler (MetalFX) | temporal, spatial, bilinear | What stands in for the title's FidelityFX upscaler; temporal is the sharpest |
| Frame generation | off, on | MetalFX frame interpolation, macOS 26 or newer. Doubles the frames shown; fast pans show streaks at the edges |
| FG motion clean-up | off, on | Mended motion vectors for frame generation: less flicker behind fast-moving things |
| Window scaling | nearest, linear, metalfx | How the picture is scaled to the window |
| Frame-rate counter | off, on | The counter at the top: fps, frame time, CPU, memory, shader progress, `FG` when frame generation runs |

### Controls page

| Option | Values | Notes |
|---|---|---|
| Mouse look speed | 0.5x to 3x | Camera speed for the mouse and trackpad |

---

## 3. Ray-traced lighting (`RAYS`)

On the native Metal backend the title's own lighting can be ray traced: lamps light their own pools, shade is shade, and headlamps throw light where they point. `RAYS` in front of the launcher picks how:

| Setting | Lighting | Needs |
|---|---|---|
| nothing (the default without replacements) | The stand-ins: the translated shaders with an even fill light in place of the rays, flatter at night | nothing |
| **`RAYS=compute`** | The title's own ray programs, unchanged: its structure builder runs on the Mac and its ray passes walk the structures as translated compute (`tools/macos/rays-compute.sh`). No Metal ray queries | nothing: no replacement shaders, nothing from `shaders/replace` is read |
| nothing, with replacements in place | Hardware ray tracing: the title's lighting programs replaced by tracing shaders that use the Mac GPU's ray-tracing hardware (`tools/macos/rays.sh`) | tracing **replacement shaders**, which **WinMac does not ship** ([shaders/replace](../shaders/replace/README.md) describes the format) |
| **`RAYS=0`** | The stand-ins even with replacements in place, about 2 fps faster than hardware ray tracing | |
| `RAYS_PLUS=1` | With hardware ray tracing: takes every replacement in `shaders/replace`, not only the tracing ones | as above |

```bash
RAYS=compute tools/macos/repro-native.sh "/path/to/<title executable>.exe"
RAYS=compute WINMAC_GAME_EXE="/path/to/<title executable>.exe" tools/macos/play-logged.sh compute1
```

**`RAYS=compute`** sets `WINMAC_BVH_BUILDER=1` (the builder's own programs run), `WINMAC_STRUCTURE_VIEWS=1` (a structure's view gives the ray programs its address; without it every ray misses), `WINMAC_BVH_BRANCH=2` (the walk's node tests branch on the node's kind: the same result, less GPU time), `WINMAC_RAY_SKIP=0`, and `WINMAC_AMBIENT` and `WINMAC_ALPHA_LIGHT` empty (the stand-ins off). It says on stderr if `WINMAC_METAL_RT` or `WINMAC_SHADER_REPLACE` is set, which belong to the hardware mode. The title keeps its own quality settings and output size, and the F10 menu is there as in the other modes. The first starts translate every shader again (its switches are part of the translation): about 4,900 programs over two starts of 2.5 minutes here. Measured on a 24 GB M5 Pro (night, standing, 1280x720 rendered for 1920x1080, frame generation off, three runs each): 18.5 fps (lowest 5 s window 16.2) with the GPU at 53 ms a frame, where the stand-ins give 22.7 fps (lowest 21.0) at 42 ms. The README's "Which to choose" says which mode suits what.

**Resolution in every mode** is the title's own unless `WINMAC_OUTPUT` sets it (below): 1920x1080 output in the Series S profile, two thirds of it a side rendered and scaled up by MetalFX temporal. A smaller size set in the title's own saved settings leaves the output at 1920x1080.

### Output size (`WINMAC_OUTPUT`)

`WINMAC_OUTPUT=<width>x<height>` makes the title's output that size, one of its display modes; on the Series S profile at most 1920x1080 (its back buffers hold no more). The title renders two thirds of it a side, as at its own size. It is the way to run `RAYS=compute` faster:

```bash
RAYS=compute WINMAC_OUTPUT=1280x720 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

| `RAYS=compute`, 24 GB M5 Pro, night, standing, frame generation off | fps (lowest 5 s window) | GPU ms |
|---|---|---|
| 1280x720 output, 853x480 rendered (two warm runs) | 24.6 (24.4), 24.4 (24.1) | 40 |
| 1920x1080 output, 1280x720 rendered (the title's own; three runs) | 18.5 on average (16.2) | 53 |

The first starts at a new size translate shaders again (about 4,200 programs over two starts at 1280x720 here). The first of them stopped by itself about a minute into play: the title's own hang check, which ends the title when frames stall that long while shaders are translated. Start it again; `WINMAC_NO_HANG_WATCHDOG=1` turns that check off.

It changes the title's code at load (`crates/winmac-loader/src/resolution.rs`), at places built in for the supported build, or named by a **title profile**'s `[resolution]` in their place (`docs/asset-policy.md`). Every place is compared before anything is written: on another build the run says `resolution not applied` and the title keeps its own size. The section, every offset an RVA in the executable and every `bytes` what is there in your copy:

```toml
[resolution]
# The block that hands the saved output size to the screen size: 61 bytes of
# mov ecx,[rip+d] / mov eax,[rsi+w] / cmp / jne / mov edx,[rsi+h] / call setter / jmp /
# mov edi,[rsi+h] / mov ebp,[rip+d] / mov ecx,eax / mov edx,edi / call setter /
# cmp ebp,edi / je / mov cl,1 / call (the height changed).
output = { rva = 0x..., bytes = [...] }
pool_check = { rva = 0x..., bytes = [0x48, 0x3d, ..., 0x76, 0x01, 0xcc] }  # cmp rax, imm32 ; jbe +1 ; int3
divide = { rva = 0x..., bytes = [0xf7, 0xb7, ...] }                        # div dword [rdi + disp32]
padding = { rva = 0x..., bytes = [0xcc, ...] }                             # 15 or more int3 of padding
modes = [[1280, 720], [1664, 936], [1920, 1080]]                           # the title's display modes
```

The run checks that each place holds those instructions and compares every byte before it writes any; one that differs leaves the title as it is (`resolution not applied`, with the reason). The start-up lines say which profile was read (`title profile`) and what came of it (`resolution on: the title's output is 1280x720`).

**After adding replacement shaders, build WinMac again.** Shader sources (`<hash>.<stage>.hlsl`) put in `shaders/replace` are compiled only when WinMac is built, into `target/shader-replace`. Run `./setup.sh` again (finished steps are skipped) or `tools/macos/winmac.sh --version`, then start the game. A folder of compiled replacements (`.dxil` with their `.views` files) named by `WINMAC_SHADER_REPLACE_DIR` needs no build; give it as a `Z:\...` path, and name the programs to replace with `WINMAC_SHADER_REPLACE=<hash>,<hash>,...` (the launcher lists them by itself only from `shaders/replace`).

---|---|
| no replacements (the default) | Rays off: the translated shaders with the stand-in lighting (an even fill light, flatter at night) |
| replacements in `shaders/replace` or `WINMAC_SHADER_REPLACE_DIR` | Rays on by default: hardware ray tracing |
| **`RAYS=0`** | Rays off even with replacements in place, about 2 fps faster |
| `RAYS_PLUS=1` | Takes every replacement in `shaders/replace`, not only the tracing ones |

**After adding replacement shaders, build WinMac again.** Shader sources (`<hash>.<stage>.hlsl`) put in `shaders/replace` are compiled only when WinMac is built, into `target/shader-replace`. Run `./setup.sh` again (finished steps are skipped) or `tools/macos/winmac.sh --version`, then start the game. A folder of compiled replacements (`.dxil` with their `.views` files) named by `WINMAC_SHADER_REPLACE_DIR` needs no build; give it as a `Z:\...` path, and name the programs to replace with `WINMAC_SHADER_REPLACE=<hash>,<hash>,...` (the launcher lists them by itself only from `shaders/replace`).

---

## 4. Mouse and keyboard

| Variable | Default | Effect |
|---|---|---|
| `WINMAC_KEYMAP` | `pc` | `legacy` brings back the older keyboard table |
| `WINMAC_MOUSE_PAD` | on | `0` turns mouse look off |
| `WINMAC_MOUSE_SENS`, `WINMAC_MOUSE_DEADZONE` | | Mouse look speed and dead zone |
| `WINMAC_STEER_RAMP` | on | A / D steering ramps to full lock in about 110 ms; `0` is instant |
| `WINMAC_STICK_DEADZONE` | `0.15` | A pad's stick dead zone |
| `WINMAC_PAD_RUMBLE` | `0` | `1` turns pad rumble on |

Left click is the right trigger and right click the left trigger, each a full press.

---

## 5. Memory

| Mac | What to do |
|---|---|
| 16 GB | `WINMAC_SET=16gb` (reads `tools/macos/sets/16gb.txt`: textures given up earlier, shader containers kept on disk) |
| 24 GB | Nothing; the launcher sets a Metal budget of 45 % of memory and logs memory every 5 s |
| 32 GB | Nothing; as 24 GB |
| 48 GB and more | Nothing. If runs slow down partway, see [SLOW-RUNS.md](SLOW-RUNS.md) for the wire limit |

If memory is tight or textures turn to coloured noise:

| Variable | Effect |
|---|---|
| `WINMAC_METAL_TEX_MIP_DROP=0..3` | Leaves out the finest levels of large textures (saves memory, less sharp). Default 0 |
| `WINMAC_METAL_BUDGET_GB=<n>` | Above this the device gives empty heaps back at once |
| `WINMAC_METAL_GOVERNOR=1` | Frees unused textures when the device nears its working set |

---

## 6. Picture and speed

| Variable | Default | Effect |
|---|---|---|
| `WINMAC_FIDELITYFX_METALFX` | `temporal` | `spatial`, `bilinear`, or `0` for the title's own upscaler |
| `WINMAC_METALFX_FG` | `1` | MetalFX frame generation; `0` off |
| `WINMAC_METALFX_FG_CLEAN` | `1` | Motion-vector clean-up for frame generation |
| `WINMAC_METAL_RETINA` | `1` | Draws at the display's own pixels. `0` if you get a black window |
| `WINMAC_METAL_PRESENT_FILTER` | `nearest` | `linear` or `metalfx` scaling to the window |
| `WINMAC_METAL_FPS_OVERLAY` | on | `0` hides the counter; `WINMAC_METAL_HUD_SCALE=1..6` sizes it |
| `WINMAC_METAL_NO_APP_NAP` | `1` | Keeps macOS App Nap away from the game's process only |
| `WINMAC_METAL_BUFFER_CACHE` | `1` | Keeps buffer view entries per recording thread while nothing moves; `0` off |
| `WINMAC_MSC_SERIAL` | `1` | One shader conversion at a time: D3DMetal's converter gave damaged programs when several ran at once (pipelines refused, a black screen); `0` lets them overlap |
| `WINMAC_EARLY_CACHED` | `1` | Pipelines started early make their programs from the Metal cache only; the others wait for the draw that asks for them. `0` converts them too |
| `WINMAC_CROWD_DENSITY` | `0.5` | How much of the title's own crowd is about, 0 to 1.5 (`0.5` or `50%`). `1` is the title's own |
| `WINMAC_TRAFFIC_DENSITY` | `0.5` | The same for vehicles, on the road and parked |
| `WINMAC_DRAW_SCALE` | `0.7` | How far the world's detail is drawn, as a part of the title's own, 0.2 to 1.5. Lower is lighter, and far things appear later. `1` leaves it alone |

**Textures packed in BCPack.** Many of the title's textures are stored in Microsoft's BCPack format. WinMac unpacks them with the format's constant tables, built in (`crates/winmac-formats/src/bcpack-tables.bin`). `WINMAC_BCPACK_TABLES=<file>` reads another copy of the tables instead (a macOS or `Z:\...` path); you should not need it.

Shader cache: the first start, and the first start after an update that changes the translator, translates every shader again: 10 minutes or more at 1 to 15 fps, with things such as water missing until their shaders are done. Quit when the counter's `Shaders N left` reaches 0 and start again. The launcher keeps the programs converted for Metal, and their compiled pipelines, in `target/metal-cache`, one folder per converter library; `WINMAC_METAL_CACHE=<folder>` moves it and `WINMAC_METAL_NO_CACHE=1` bypasses it.

---

## 7. `settings.ini`

The F10 menu writes `settings.ini` beside the saves:

```
<Wine prefix>/drive_c/users/crossover/AppData/Local/winmac/data/<title id>/settings.ini
```

The default prefix is `target/wineprefix-play` (set `WINEPREFIX` to use another). You can edit the file by hand with the game closed. Example:

```ini
[picture]
upscaler = temporal
frame_generation = on
frame_generation_cleanup = on
present_filter = metalfx
frame_counter = on

[controls]
mouse_speed = 1x
```

A value the option does not take is reported in the log and ignored. Keys from older versions are left in the file and not used.

---

## 8. When something is wrong

| Symptom | Try |
|---|---|
| Input stops right after an update, or the mouse does nothing | Build the Metal bridge again (`sh tools/macos/metal-bridge.sh target/metal <mingw compiler>`). A bridge older than the program reads the wrong fields |
| A crash some seconds into the start after an update | The same: rebuild the bridge |
| Skin or other surfaces in one flat colour, `BCPack requests fail` in the log | The BCPack tables did not load: unset `WINMAC_BCPACK_TABLES`, or check the file it names (section 6) |
| Very slow first minutes | Shaders are being translated; watch the counter's `Shaders N left` |
| Black window | `WINMAC_METAL_RETINA=0` |
| Runs slow down after hours of play | App Nap or the wire limit: see [SLOW-RUNS.md](SLOW-RUNS.md) |
| A pad is not seen | [macos.md](macos.md), game controllers |

More switches, and the problems they solve: [macos.md](macos.md).
