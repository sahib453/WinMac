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
In the launcher’s **Advanced** tab, search for `WINMAC_SKIP_CPU_CHECK`, enable it and enter `1` only if your environment can execute AVX2 instructions despite failing the startup check. This skips the check alone. Without AVX2 support or emulation, the game can still crash with an illegal instruction. Leave it disabled by default.


The launchers press Enter on the first screens (20, 30 and 40 s in) so a start reaches the menu by itself. `WINMAC_KEYS=` (empty) turns that off.

Intro movies: `WINMAC_SKIP_MOVIES=all` tells the game its Bink movies are not there, so it goes on without them. A list of file names picks some (`WINMAC_SKIP_MOVIES=intro*.bk2,logo.bk2`; `*` is any run of letters, case is ignored). Each movie the game opens is logged once with its name (`a Bink movie opened`), so a `play-logged.sh` log shows which to list. Off by default: a game may wait for a movie it cannot open. If a start hangs at a black screen with it on, unset it.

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
| Frame-rate counter | off, on | The counter at the top: fps, frame time, CPU, memory, Metal pipeline progress, `FG` when frame generation runs |

What frame generation costs: on a 24 GB M5 Pro standing in the city (1920x1080 output, a 3008x1632 window,
one 100 s run each), frame generation took about 2.4 ms of GPU time for each real frame (32.7 ms with it off,
35.0 to 35.1 ms with it on), and with the GPU already busy the whole time the real frame rate went from 29.8 to
27.9 to 28.0 while the window showed twice that. The motion clean-up and the guard were not measurable in it:
35.0 ms with both off, 35.1 ms with both on. The time is MetalFX's interpolation and the second picture drawn
to the window. When frame generation is on and makes no frame, the log says why once, in a line starting
`winmac_metal: frame generation makes no frame:`.

### Controls page

| Option | Values | Notes |
|---|---|---|
| Mouse look speed | 0.5x to 3x | Camera speed for the mouse and trackpad |

---

## 3. Ray-traced lighting (`RAYS`)

On the native Metal backend the title's own lighting can be ray traced: lamps light their own pools, shade is shade, and headlamps throw light where they point. `RAYS` in front of the launcher picks how:

| Setting | Lighting | Needs |
|---|---|---|
| nothing (bundled shaders only) | The stand-ins: the translated shaders with an even fill light in place of the rays, flatter at night | nothing |
| **`RAYS=compute`** | The title's own ray programs, unchanged: its structure builder runs on the Mac and its ray passes walk the structures as translated compute (`tools/macos/rays-compute.sh`). No Metal ray queries | Includes [eight compute shaders](../shaders/replace/README.md) by default. Set `WINMAC_COMPUTE_PACK=0` to disable them |
| **`RAYS=1`** | Metal hardware ray tracing with [64 bundled tracing shaders](../shaders/replace/README.md) and eight compute helpers | Native Metal backend. Also selected automatically with top-level `.compute.views` files or `WINMAC_SHADER_REPLACE_DIR` |
| **`RAYS=0`** | The stand-ins even with local tracing replacements installed | |
| `RAYS_PLUS=1` | With hardware ray tracing: takes all replacements in `shaders/replace` and `shaders/replace/rt` | as above |

```bash
RAYS=compute tools/macos/repro-native.sh "/path/to/<title executable>.exe"
RAYS=compute WINMAC_GAME_EXE="/path/to/<title executable>.exe" tools/macos/play-logged.sh compute1
```

**`RAYS=compute`** sets `WINMAC_BVH_BUILDER=1` (the builder's own programs run), `WINMAC_STRUCTURE_VIEWS=1` (a structure's view gives the ray programs its address; without it every ray misses), `WINMAC_BVH_BRANCH=3` (branch by node kind and box layout with compact parallel ray tests), `WINMAC_RAY_SKIP=0`, and `WINMAC_AMBIENT` and `WINMAC_ALPHA_LIGHT` empty (the stand-ins off). The launcher warns if `WINMAC_METAL_RT` is also set. The title keeps its own quality settings and output size, and the F10 menu is there as in the other modes. The first starts translate every shader again (its switches are part of the translation): about 4,900 programs over two starts of 2.5 minutes here. Measured on a 24 GB M5 Pro (night, standing, 1280x720 rendered for 1920x1080, frame generation off, three runs each): 18.5 fps (lowest 5 s window 16.2) with the GPU at 53 ms a frame, where the stand-ins give 22.7 fps (lowest 21.0) at 42 ms. The README's "Which to choose" says which mode suits what.

Mode 3 reuses direction signs across four child boxes and simplifies parallel ray tests. Use `WINMAC_BVH_BRANCH=2` for the previous implementation. Experimental `WINMAC_BVH_BRANCH=4` builds on mode 3. When a 32-bit box node straddles two 64 KiB pages, it fetches the remaining 48 bytes only through the second page's view. Each mode warms a separate shader cache.

To compare the compute pack, build with `tools/macos/winmac.sh --version` and run the same save with `RAYS=compute` and `WINMAC_COMPUTE_PACK=0` or `1`. Keep the BVH mode fixed. The pack changes auxiliary passes, leaving ray traversal in compute. The log reports `shader replaced hash=` for each active replacement. A custom `WINMAC_SHADER_REPLACE` list overrides the pack.

On native Metal, `WINMAC_METAL_LIGHTING_OPT=1` (default) enables compiler cleanup for two classified lighting gather shaders. Each gets a separate cache entry on first use. Set `WINMAC_METAL_LIGHTING_OPT=0` to restore the original translations. Ray counts, shadow resolution and MetalFX settings stay the same.

Set `WINMAC_METAL_REFLECTION_OPT=1` to test the same compiler cleanup on 16 reflection material shaders. Each selected shader compiles once into a separate cache entry. This switch is independent of `WINMAC_METAL_LIGHTING_OPT`. Set `WINMAC_METAL_REFLECTION_OPT=0` (default) to use the original translations.

Hardware rays use `WINMAC_METAL_RT_OVERLAP=1` by default. Metal can run consecutive geometry preparation jobs together when they use the same pipeline and write disjoint ranges in the same private buffer. Set `WINMAC_METAL_RT_OVERLAP=0` to restore a barrier between jobs when comparing performance or troubleshooting rendering issues.

To profile the ray passes, set `WINMAC_METAL_GPU_TIMES=2 WINMAC_METAL_GPU_TIMES_ROWS=600 WINMAC_PROGRAM_NAMES=1` for both logged launches. Use a warm cache and the same view. Pick a program that runs once per rendered frame from the output of `tools/macos/score-compute.py --details` and pass its exact name as the marker.

```bash
tools/macos/score-compute.py --details --frame-marker "<program name>" bench-logs/branch2.log bench-logs/branch3.log
```

The first column estimates GPU milliseconds per rendered frame, counting all dispatches of each program. The marker must appear in every report in a single row with no mixed encoders. Check the dispatch counts against the frame summaries. A report boundary can fall partway through a frame.

**Default resolution** is the title's own unless `WINMAC_OUTPUT` sets it (below): 1920x1080 output in the Series S profile, 1120×624 internal rendering at Balanced (58%) on the supported build, scaled up by MetalFX temporal on native Metal. A smaller size set in the title's own saved settings leaves the output at 1920x1080.

### Compute ray measurements on the M5 Pro

The following runs used a 24 GB M5 Pro, the same nighttime save, 1280×720 rendering, 1920×1080 output and frame generation off. The eight bundled shaders were active throughout. `tools/macos/score-window.py 76 105` selected about 25 seconds of gameplay per log. The camera angle matched, traffic varied and all four runs reported zero GPU errors.

| Run | Rendered FPS | GPU ms/frame |
|---|---:|---:|
| Mode 3, earlier run | 19.15 | 51.38 |
| Mode 4 | 19.05 | 51.62 |
| Mode 3, repeat | 18.69 | 52.68 |
| Mode 3 with an additional volumetric lighting shader | 19.29 | 50.96 |

Mode 4 fell within the observed range for mode 3. The default stays at 3. The last run used a local build of a 16-stride volumetric lighting shader (`6697dff15287e544.compute.hlsl`). Its pass took 0.183 ms per frame versus 0.209 ms in the mode 3 repeat, measured over the last five GPU reports. Other passes varied by more than this difference. The extra shader remains outside the pack pending broader visual and performance tests.

### Balanced rendering

```bash
RAYS=1 WINMAC_UPSCALER_MODE=balanced tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

At 1920×1080 output this asks the game for 1120×624 internal rendering instead of 1280×720, about 24% fewer pixels. The window, UI output resolution and lighting selection stay the same. Fine details may look softer. Balanced (58%) is the default for all lighting modes. Choose **Graphics → Render quality → Quality** or set `WINMAC_UPSCALER_MODE=quality` for the game’s original render dimensions.

This startup option uses the FidelityFX render-size function on the supported executable. It checks the executable hash and function entry before installing the hook. Other builds keep their own dimensions. The balanced size is 58% per side rounded to 16 pixels, capped at the game's own size. Check `MetalFX upscaling first dispatch` in the log to verify input and output dimensions.

For experiments, `WINMAC_UPSCALER_MODE` also accepts whole percentages from `58%` through `66%`. For a little more detail, `RAYS=1 WINMAC_UPSCALER_MODE=60%` requests 1152×656 at 1080p output. Include the percent sign. `balanced` is equivalent to `58%`. `quality` keeps the original size, which is slightly higher than `66%`.

### Experimental M1 and M2 profile

Rebuild the Metal bridge, then start with

```sh
WINMAC_APPLE78=1 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

On Apple GPU families 7 and 8 this sets 1280×720 output and disables Retina
drawing. Explicit `WINMAC_OUTPUT` and `WINMAC_METAL_RETINA` values win.
Render quality, frame generation and memory settings keep their usual
defaults. A new output size may need several starts to warm the shader cache.
The profile is off by default. Other families and unavailable probes leave
the launcher defaults unchanged. Omit `WINMAC_APPLE78` to turn it off.

On M2 the profile also sets `WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=2`.
This puts a fence before an indirect dispatch when earlier GPU work may
have written its arguments. It can increase frame time. Set the variable
to `1` to compare the usual scheduling on the same scene.

### Output size (`WINMAC_OUTPUT`)

The bridge keeps the temporal scaler the upscale last had made (sizes, formats and flags) beside
the shader cache, in `temporal-scaler.key`, and the next start makes the same one in the background
at its first present, while the menus show. The first upscale in the world then takes it (the log says
`reusing prewarmed MetalFX temporal scaler`) and does not wait for its making with the submit lock held.
A first use that comes while it is still being made waits for the rest of it. A key that no longer fits
(another output or render size) is not used: the upscale makes its own, as before, and that one is kept
for the next start. A first start, and a start with `WINMAC_METAL_CACHE=0`, have no key.

`WINMAC_METALFX_PREWARM=1120x624,1920x1080` (render size, output size) makes that scaler instead of the
remembered one, for the usual fixed-size RGBA16Float, Depth32Float_Stencil8 and RG16Float inputs with no
extra flags. `WINMAC_METALFX_PREWARM=0` makes none in the background. Compare the first temporal frame and
earlier menu frames with `WINMAC_METAL_HITCH_MS=1` on repeated warm-cache starts.

`WINMAC_OUTPUT=<width>x<height>` makes the title's output that size, one of its display modes; on the Series S profile at most 1920x1080 (its back buffers hold no more). At 1280×720 output, Balanced renders at 736×416 on the supported build. It is the way to run `RAYS=compute` faster:

```bash
RAYS=compute WINMAC_OUTPUT=1280x720 tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

| `RAYS=compute WINMAC_UPSCALER_MODE=quality`, 24 GB M5 Pro, night, standing, frame generation off | fps (lowest 5 s window) | GPU ms |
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
| `WINMAC_TRIM_DEFER=1` | Experimental, off by default. With mip handles on the card, defer the submission-time cache check if the store is busy. After three consecutive deferrals the next check waits for the lock. Releasing a texture still enforces the cache limit. |

---

## 6. Picture and speed

| Variable | Default | Effect |
|---|---|---|
| `WINMAC_FIDELITYFX_METALFX` | `temporal` | `spatial`, `bilinear`, or `0` for the title's own upscaler |
| `WINMAC_FSR4` | off; WinMac.app: on once installed | `1`: AMD's FSR 4 upscales in MetalFX temporal's place, which keeps thin things such as wires whole in motion. Optional: WinMac.app's **System → FSR 4 upscaler → Install FSR 4**, or `sh tools/macos/fsr4/install.sh`, sets it up once ([tools/macos/fsr4/README.md](../tools/macos/fsr4/README.md)). Frame generation works with it as with MetalFX temporal. Needs 1920×1080 output |
| `WINMAC_FSR4_MODE` | `lite` | The FSR 4 model: `lite` (4.1.2 INT8 Lite), `lite-pixfix` (Lite with the port's pixelization fix), `full` (the 4.1.1 model), `full-exact` (the same with exact math), `full-lossy` (the 4.1.1 model on fewer frames). The full models cost more GPU time |
| `WINMAC_METALFX_FG` | `1` | MetalFX frame generation; `0` off |
| `WINMAC_METALFX_FG_CLEAN` | `1` | Motion-vector clean-up for frame generation |
| `WINMAC_METALFX_FG_PRESERVE` | `1` | With motion clean-up on, keep valid motion at vehicle edges and repair invalid vectors. Set `0` to widen foreground motion by one pixel. |
| `WINMAC_METALFX_FG_GUARD` | `1` | Reduce seams and duplicate outlines in generated frames when both rendered frames agree. Set `0` to disable this correction if fast-moving detail looks soft. |
| `WINMAC_METAL_AMBIENT_RECIP` | on for estimated lighting | `1` computes the estimated lighting weights with reciprocals. Keeps all samples, with small rounding changes. Applies only to `WINMAC_AMBIENT=estimate`. |
| `WINMAC_METAL_AMBIENT_SHADE` | on for estimated lighting | `1` reuses reciprocals in the full-resolution estimated light pass. Keeps all 12 occlusion samples. Can be combined with `WINMAC_METAL_AMBIENT_RECIP`. |
| `WINMAC_METAL_AMBIENT_LARGE_GROUPS` | on for estimated lighting | `0` restores 8×8 groups. The launcher uses 32×32 groups for native estimated shading when the pipeline supports 1,024 threads. Falls back to 8×8. |
| `WINMAC_METAL_AMBIENT_DEPTH_CACHE` | on for estimated lighting on native Metal | Set `0` to disable. Saves the 160×90 gather depths in a 56.25 KiB GPU buffer for the immediately following estimated lighting pass. Reuse requires the same depth texture and constants. Compiles two additional pipelines on first use and falls back to the original paths if unavailable. |
| `WINMAC_METAL_AMBIENT_CACHED_GROUPS` | off | With `WINMAC_METAL_AMBIENT_DEPTH_CACHE=1`, set to `1` to use 16×48 groups for cached shading only, falling back to 8×8 if unsupported. Overrides `WINMAC_METAL_AMBIENT_LARGE_GROUPS` only for that pass. |
| `WINMAC_METAL_AMBIENT_UNROLL` | on for estimated lighting | `0` restores the compiler default. The launcher asks Metal to unroll the estimated lighting gather loop six iterations at a time. Keeps all 2,304 cells per point. |
| `WINMAC_AUDIO_STEADY` | on for native Metal | Retry a full spatial audio buffer at 1 ms intervals for up to 40 ms. Set `0` to return the error immediately. |
| `WINMAC_AUDIO_PRIORITY` | on for native Metal | The title's mixer thread on macOS's real-time policy and the audio decoder threads at high priority. With `WINMAC_PROCESS_PRIORITY` it keeps the mixer at its 187.5 blocks a second while other programs load every core. `0` turns it off; `WINMAC_AUDIO_RT=0` keeps the mixer off the real-time policy. |
| `WINMAC_PROCESS_PRIORITY` | on for native Metal | The process above normal priority and out of the efficiency mode, so other programs' work does not hold its threads back. `0` turns it off. |
| `WINMAC_AUDIO_DIAG` | off | `1` logs mixer timing, opened spatial streams, full buffers, failures and maximum retry time. `mixer_hz` under 187 in an `audio diag` line means the title's mixer made fewer blocks than play in that time (heard as stutter). With the Wine built by `setup.sh`, a `winmac_coreaudio: stream ... ran dry` line says how often the output buffer had less than CoreAudio asked for. Run `python3 tools/macos/underrun-summary.py < run.log` to count reported underruns. Wine omits quiet intervals, so the report count cannot tell you how long the run lasted. |
| `WINMAC_AUDIO_CUSHION_MS` | off | `1` to `100`: playback of the title's output stream waits at its start, and after it ran dry, until that many milliseconds are held, and the buffer is that much longer. Adds that much latency. For Macs whose log shows `ran dry` lines again and again; not measured to help yet. Needs the Wine built by `setup.sh`. |
| `WINMAC_METAL_ERROR_ENCODERS` | `0` | Set to `1` to log faulted encoders. Compute notes show depth copy modes and direct or indirect pipeline handle changes followed by @ and a command stream word offset. Notes are length limited. An encoder can contain several programs. |
| `WINMAC_METAL_RETINA` | `1` | Draws at the display's own pixels. `0` if you get a black window |
| `WINMAC_METAL_PRESENT_FILTER` | `nearest` | `linear` or `metalfx` scaling to the window |
| `WINMAC_METAL_ASPECT_16_9` | `1` | **Graphics → Aspect ratio** applies on the next launch. **Fit 16:9** keeps the picture centered in windowed and fullscreen modes with black bars where needed. **Stretch to fill** (`0`) uses the entire window, which can distort the picture. |
| `WINMAC_METAL_FPS_OVERLAY` | on | `0` hides the counter; `WINMAC_METAL_HUD_SCALE=1..6` sizes it |
| `WINMAC_METAL_NO_APP_NAP` | `1` | Keeps macOS App Nap away from the game's process only |
| `WINMAC_METAL_CPU_TIMES` | unset | Set to `1` for five-second bridge reports. GPU intervals include MetalFX and presentation. “Before commit” is the part of idle time before the CPU submitted the next buffer. Pacing and loading can contribute. Scratch savings count cumulative requests, not resident memory. Unset to disable. |
| `WINMAC_METAL_BUFFER_CACHE` | `1` | Keeps buffer view entries per recording thread while nothing moves; `0` off |
| `WINMAC_METAL_SYNC_SCRATCH` | off | `1` reuses empty descriptor vectors on each recording thread, up to 640 KiB per thread |
| `WINMAC_PACKET_REUSE` | off | `1` borrows large single Metal command segments and defers assembly of multi-segment batches to the submit thread. Single segments up to 640 bytes keep the copy path. Retains up to 1 MiB of scratch space. |
| `WINMAC_PACKET_WINDOW` | on for native Metal | Set `0` to disable. `1` raises the Metal batch merge threshold from 56,000 to 88,000 words when at least two jobs remain queued and the next is a nonempty batch. Does not wait for more work. |
| `WINMAC_BIND_REUSE` | on for native Metal | Set `0` to disable. `1` skips redundant bindings within a Metal encoder. Compares up to 1,024 bytes of compute arguments or 256 bytes per render stage, and reuses vertex and geometry bindings where possible. |
| `WINMAC_METAL_HEAP_ASSIST` | off | `1` keeps Metal descriptor passes of up to 4,096 slots on the caller. Larger parallel passes use the existing heap workers with the caller (`WINMAC_HEAP_LOCKS=1`, `WINMAC_HEAP_SYNC_THREADS=4`), falling back to Rayon if unavailable. |
| `WINMAC_GLASS_LIMIT` | off | Experimental highlight control for one static glass mesh/pixel pair. Try `0.25`. RGB peaks above half the limit roll off toward it, with alpha unchanged. Values outside `0.0001` to `64` disable it. Other glass, including vehicle windows, is unaffected. |
| `WINMAC_SHADOW_26` | off | Set to `1` to share samples between adjacent pixels of the supported density shadow blur (a 256×256 or 512×512 source into a 256×256 target). After three consecutive texture size or mip mismatches, that axis uses the original shader directly for 60 eligible dispatches before retrying. |
| `WINMAC_EXCHANGE_28` | off | On macOS 26+, set to `1` with `WINMAC_EXCHANGE_DXIL` pointing to the [locally generated HairOnly variant](frame-replay.md#haironly-simd-exchange). The bridge verifies both shader digests and falls back to the original on incompatible inputs. |
| `WINMAC_MIP_BANDS` | off | `1` splits large streamed 2D mip levels across the storage thread and up to three helpers. |
| `WINMAC_UPLOAD_ASSIST` | off | `1` lets the Metal submission thread share dirty texture preparation with three dedicated helpers. Try it for upload stalls during streaming. The extra threads may compete with other CPU work. Restart to change it. |
| `WINMAC_MSC_SERIAL` | `1` | One shader conversion at a time: D3DMetal's converter gave damaged programs when several ran at once (pipelines refused, a black screen); `0` lets them overlap |
| `WINMAC_EARLY_CACHED` | `1` | Pipelines started early make their programs from the Metal cache only; the others wait for the draw that asks for them. `0` converts them too |
| `WINMAC_CROWD_DENSITY` | `0.5` | How much of the title's own crowd is about, 0 to 1.5 (`0.5` or `50%`). `1` is the title's own |
| `WINMAC_TRAFFIC_DENSITY` | `0.5` | The same for vehicles, on the road and parked |
| `WINMAC_DRAW_SCALE` | `0.7` | How far the world's detail is drawn, as a part of the title's own, 0.2 to 1.5. Lower is lighter, and far things appear later. `1` leaves it alone |

**Textures packed in BCPack.** Many of the title's textures are stored in Microsoft's BCPack format. WinMac unpacks them with the format's constant tables, built in (`crates/winmac-formats/src/bcpack-tables.bin`). `WINMAC_BCPACK_TABLES=<file>` reads another copy of the tables instead (a macOS or `Z:\...` path); you should not need it.

**Shader cache.** Native Metal launches prepare the pack before play by default. `WINMAC_PREWARM=0` skips preparation, `1` forces a rescan and `only` prepares shaders without starting the game. Automatic launches skip completed passes. Use a forced rescan after manually removing individual cache entries. Apple's converter output and the compiled GPU pipelines are kept too, in the `metal` folder beside the translated shaders (`target/wineprefix-play/drive_c/users/crossover/AppData/Local/winmac/cache/metal`), so later starts skip that work as well. New pipelines are saved in small batch files (`pipelines-*.metallib`) every 256 pipelines, 30 s after the first new one, and when the game quits. A new converter (a D3DMetal update) or GPU starts a new folder. `WINMAC_METAL_CACHE=<folder>` moves it; `WINMAC_METAL_CACHE=0` or `WINMAC_METAL_NO_CACHE=1` turns it off.

**Recent Metal pipelines.** After playing, you can prepare matching pipelines from your play history and exit. This is useful after a Metal cache reset if the pipeline history is still available. Use the same rendering options and cache folders as during play. For example, with hardware ray tracing run

```bash
RAYS=1 WINMAC_PREWARM=recent tools/macos/repro-native.sh "/path/to/game.exe"
```

In WinMac.app, choose **Graphics → Prepare recent pipelines** for the same one-time operation with your current settings. Follow progress in Session. The command reports progress, archive hits and additions. It can take several minutes. It skips the full shader scan and leaves the usual shader preparation setting unchanged. Without matching history it builds nothing. New scenes and pipelines the pack cannot reproduce still need work during play.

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

With the native Metal launcher, an explicit `WINMAC_METALFX_FG=0` or
`WINMAC_METALFX_FG=1` overrides `frame_generation` for that launch.
`WINMAC_METALFX_FG_CLEAN` works the same way for `frame_generation_cleanup`.
Omit either switch to use its saved setting. Launching leaves the file
unchanged. You can still change and save either option in F10.

A value the option does not take is reported in the log and ignored. Keys from older versions are left in the file and not used.

---

## 8. When something is wrong

| Symptom | Try |
|---|---|
| Input stops right after an update, or the mouse does nothing | Build the Metal bridge again (`sh tools/macos/metal-bridge.sh target/metal <mingw compiler>`). A bridge older than the program reads the wrong fields |
| A crash some seconds into the start after an update | The same: rebuild the bridge |
| Skin or other surfaces in one flat colour, `BCPack requests fail` in the log | The BCPack tables did not load: unset `WINMAC_BCPACK_TABLES`, or check the file it names (section 6) |
| Very slow first minutes | The in-game `Pipelines` row shows pending Metal pipelines. This queue can grow as you encounter new scenes, even after the shader pack scan finishes. |
| Black window | `WINMAC_METAL_RETINA=0` |
| Runs slow down after hours of play | App Nap or the wire limit: see [SLOW-RUNS.md](SLOW-RUNS.md) |
| A pad is not seen | [macos.md](macos.md), game controllers |

More switches, and the problems they solve: [macos.md](macos.md).

## Metal frame pacing diagnostics

Set `WINMAC_PACE_32=1` before launch with a rebuilt Metal bridge. Save
stderr and the application's timestamped log together for one session.
Unset the variable and restart to disable the extra logging. Per-frame
logging and callbacks add overhead, so use this mode for diagnosis.

```sh
python3 tools/macos/frame-pace.py session.log > report.json
python3 tools/macos/frame-pace.py session.log --span 100:300 --span 300:500
```

Use actual `metal frame summary` frame numbers as endpoints. The first
endpoint is excluded and the second included. Without `--span`, the tool
uses the first and last summaries. At least two are required. Older logs
without `pace32` ticks still provide summary statistics. Times use UTC.

`interval_ms` measures consecutive bridge ticks. `display_ms` uses sorted
positive presentation timestamps, including generated frames. Missing
callbacks or zero timestamps alone do not prove dropped frames. `longest`
lists up to ten tick intervals with available hitch information. Sample
percentiles use the zero-based index `floor((n-1)*p)`.

`fg_us` and `real_us` measure drawable acquisition. `cb_us`, `rc_us` and
`free_us` accumulate CPU time for command buffer commits, residency commits
and handle releases. Concurrent operations can overlap and counters may
straddle a tick boundary. `pending` and `peak` track outstanding timed
command buffers. Shader translation overlap is elapsed wall time, not a
measurement of time blocked on compilation.

### Submission queue and texture sweeps

Set `WINMAC_QUEUE_TRACE=1` before launch to add `metal queue timing` and
`texture sweep` records to the native Metal log. This works independently
of `WINMAC_PACE_32`. Unset the variable and restart to disable. Logging
every nonempty batch can change timings and generate large logs.

Run `python3 tools/macos/frame-pace.py session.log` and inspect each span's
`submission` and `texture_sweep` sections. Times below are in microseconds.

- `enqueue_us` measures the first batch's wait to acquire the queue lock.
  `queue_us` runs from that acquisition to the worker's merge decision,
  after any wait for an upload's following batch.
- `held_us` covers the interval from that decision through lock release.
  `merged_held_us` selects submissions combining multiple jobs, including
  upload prefixes. `prepare_us` includes this interval and payload assembly.
- `bridge_us` measures the CPU call to submit the words. GPU completion
  may occur later. `wide` counts payloads above 56,000 words.
- `sweep_us` measures the texture cleanup pass. `candidates` counts the
  eviction candidates collected. `empty` counts passes with none.

The worker records the current frame at selection time. It may differ
from the displayed frame. Timestamps must be monotonic within a batch.
Out-of-order batches count toward `invalid` and are excluded from timing
distributions. Older `flow936` records are accepted, including their
detached-merge flag. The new records describe the standard locked merge.
Do not add overlapping intervals or independently computed percentiles.

### Metal command buffer timing

Set `WINMAC_PACE_32=1`, `WINMAC_METAL_HITCH_MS=1` and
`WINMAC_METAL_COMMIT_LOG=1` for a diagnostic launch. Save stderr and the
timestamped frame summaries together. Detailed logging adds overhead.
Unset these variables afterwards.

`python3 tools/macos/frame-pace.py session.log` adds `command_buffers`
when the log contains command buffer records and both span endpoints
have pacing ticks. The submission timestamp selects the span, excluding
the first tick and including the last. Times are in microseconds. The
bridge logs timestamps in 0.01 ms steps, so short stages can round to zero.

- `to_gpu_us` runs from the bridge's pre-commit timestamp to GPU start.
- `gpu_us` covers GPU execution. `callback_us` runs from GPU end to the
  completion handler. `total_us` spans all three stages.
- `kernel_us` reports the separate Metal kernel timestamp interval when
  available. It may overlap the other stages.
- `invalid` counts records with missing or reversed GPU times. The tool
  excludes them from the distributions and ignores truncated lines.

To check a local bridge without launching a game, run from the repository root:

```sh
sh tools/macos/metal-bridge.sh target/metal tools/macos/gnullvm-cc.sh
bash tools/macos/tests/bridge-latency.sh
```

The x86_64 harness verifies synthetic compute results with one and three
submissions allowed in flight. `cpu_submit_us` times the entire bridge
call and overlaps the submission timeline. These limits describe queue
depth, and the test does not measure display latency.

### Sustained command buffer timing

Set `WINMAC_METAL_TIMING_WINDOWS=1` before launch to log one summary per
256 completions of command buffers submitted through `commit_timed`.
This works independently of `WINMAC_PACE_32`. Leave `WINMAC_METAL_COMMIT_LOG`
unset to avoid per-submission logs. Unset the new switch and restart to
disable collection. The final partial window is omitted.

Run `python3 tools/macos/frame-pace.py session.log`. A log containing only
`sustain40 window` lines is sufficient. `sustain40_entire_log` always covers
the whole file, even when `--span` selects a frame range for other metrics.
Frame spans require at least two frame summaries.

Each window reports the peak number of outstanding submissions observed
at commit, P99 time to GPU start, GPU duration and callback delay, plus
median, P99 and maximum time from pre-commit to callback. Durations are in
microseconds. `first_ns` and `last_ns` bound the callback timestamps.
`invalid` counts missing or out-of-order timing samples. Windows with no
valid samples are excluded from timing distributions.

`worst` selects the window with the highest total P99. `per_window`
summarizes window statistics, so its percentiles cannot be read as pooled
percentiles of individual submissions. Queue depth here counts command
buffers, not frames on screen. Collection adds callback and sorting work.

After building the bridge as above, run
`bash tools/macos/tests/bridge-latency.sh --windows` to check one, two
and three submissions in flight, partial windows and disabled collection.

### Slow residency flushes

Set `WINMAC_METAL_RESIDENCY_TRACE=1` before starting the rebuilt bridge.
This records a `residency41 slow` line on stderr when a residency flush
takes at least 1 ms. Unset the variable and restart to disable it.
The switch works independently of command buffer and frame pacing logs.

Run `python3 tools/macos/frame-pace.py session.log`. A log with just slow
flushes is sufficient. The `residency41_slow_entire_log` section groups
events by phase across the whole file, even when using `--span`.

| Phase | Call site |
|---|---|
| 0 | Presentation and pre-MetalFX flushes |
| 2 | Submission |
| 3 | Background residency worker |

`lock_us` measures the wait for the residency lock. `drain_us` covers
collecting and applying pending changes. `commit_us` covers the set commit
and its timing setup. `request_us` covers the subsequent residency request
when required. `adds` and `removes` count queued allocations only.
The separate immediate residency entry is excluded.

Each phase reports the slow event count, the event with the largest
`total_us` and distributions for the recorded events. Stage times are
truncated to whole microseconds, so their sum can be up to 3 µs below
the total. The percentiles describe only slow flushes. They cannot tell
how often a flush is slow or whether it delayed a displayed frame.

Run `sh tools/macos/tests/residency-trace.sh` for the threshold and
accounting checks with a real Metal residency set and a controlled clock.

### Texture replacement and residency stress test

On a Mac with Metal residency set support, run the standalone x86_64
test from the checkout root. It compiles the bridge source and uses
synthetic data. No game session or Wine installation is required.

```sh
out=$(mktemp -d)
bash tools/macos/tests/texture-pressure.sh 100 > "$out/pressure.json"
MTL_DEBUG_LAYER=1 WINMAC_METAL_RESIDENCY_TRACE=1 \
    bash tools/macos/tests/texture-pressure.sh 12 > "$out/check.json" 2> "$out/trace.log"
python3 tools/macos/frame-pace.py "$out/trace.log"
```

The optional round count defaults to 10. Each mode starts with two
untimed rounds. The pool holds 8,192 private 128×128 R32Uint textures
(512 MiB of texture data). Allow additional memory for buffers and driver
allocations. Each round replaces 0, 1, 4, 16, 64, 127, 128, 129 and 257
textures in turn. The test checks membership, uploads and reads back each
replacement plus one retained texture, then verifies the final set is empty.

`sync` runs first, followed by `background` in a separate process with
the asynchronous worker enabled. Both use queued changes and a detached
residency set. `replace_us` includes allocation and queueing. `flush_us`
measures the foreground flush, which can overlap background activity.
`submit_us` measures the command buffer commit call. `end_to_end_us`
includes data preparation and waiting for completion, before comparison.
`allocated_mib` samples device allocation after completion.

The test waits before replacing textures again. It does not exercise the
Rust eviction policy or concurrent use across frames. The fixed run order
and extra diagnostics can affect timings. Keep validation runs separate
from timing runs. The trace analyzer needs at least one slow event when
there are no frame summaries.

### Early background residency commits

`WINMAC_METAL_RESIDENCY_EARLY=1` lets the background worker finish collecting
changes after a quiet interval. It requires `WINMAC_METAL_ASYNC_RESIDENCY=1`,
`WINMAC_METAL_RESIDENCY_QUEUE=1` and `WINMAC_METAL_RESIDENCY_DETACH=1`.
By default the worker sleeps for 2 ms. With early collection it samples a
counter of queued additions and removals roughly every 250 µs and stops
when the counter is unchanged or the 2 ms collection budget expires. The
scheduler can delay wakeups. The counter only guides timing. The foreground
path still drains pending changes under the same locks before first use.
An early commit can reduce foreground waiting or split a burst into more
commits. Unset the switch or set it to `0` to restore the fixed wait.

```sh
bash tools/macos/tests/texture-pressure.sh --early 120
MTL_DEBUG_LAYER=1 bash tools/macos/tests/texture-pressure.sh --early 3
```

`--early` runs four background processes in sequence (fixed, early, early,
fixed). Each prepares upload data before flushing and requests an extra
0, 1 or 3 ms of preparation time on successive measured rounds. Use a
multiple of three rounds for equal coverage. `end_to_end_us` includes that
delay. Each mode pools its two processes by replacement count and reports
all nonzero counts together under `replacements`. Compare the two modes
within this test, since the default test prepares uploads after flushing.
