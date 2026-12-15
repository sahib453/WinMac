# Native FSR 4 for WinMac

This optional adapter encodes the **FSR 4.1.2 INT8 Lite** temporal upscaler.
Apple GPU family 10 (M5) runs it with Metal Performance Primitives; M1 to M4
run the same model through the port's slower simdgroup kernels. It uses the
community
[Metal port at v3.2](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/tree/e9d12070dd9b81dc7ec1725368c71a4d3859a108)
or [the native port at crossover-v4.8](https://github.com/pikandchute/fsr4-native-macos/tree/crossover-v4.8).
The adapter verifies each supported source tree separately. Each version
requires the matching graph revision, v3 and v5 respectively.
AMD describes the upstream algorithm in
[FSR Upscaling](https://gpuopen.com/amd-fsr-upscaling/).
This is an experimental Apple Silicon integration. Image sharpening is
outside the adapter; frame generation stays MetalFX's.

## Install

```sh
sh tools/macos/fsr4/install.sh
```

In WinMac.app the same is **System → FSR 4 upscaler → Install FSR 4**, offered
once WinMac itself is set up. **Skip for now** puts it off; the panel keeps an
**Install** button, and **Reinstall** once it is there.

One command, safe to run again. It needs macOS 26 or newer, Python 3, Rosetta,
a finished `./setup.sh` and, for the full models, Xcode with the Metal
toolchain (`xcodebuild -downloadComponent MetalToolchain`; without it, see
"Without Xcode" below). It

1. downloads `fsr4-mac-v3.2-crossover.zip` from the port's
   [v3.2 release](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/releases/tag/crossover-v3.2)
   (30 MB, checked against its SHA-256) into
   `~/Library/Application Support/WinMac/fsr4-native-macos-v3.2`, or the folder
   `WINMAC_FSR4_ROOT` names. That release carries the model data;
2. compiles the graphs and native weights for every mode below with the
   port's own tools, inside that folder (about a minute);
3. runs `smoke.sh` for each mode on this Mac's GPU;
4. builds the bridge with the adapter into `target/metal-fsr4`
   (`WINMAC_BUILD_FSR4=1 tools/macos/metal-bridge.sh`). The regular bridge in
   `target/metal` is not touched and needs none of this.

### Without Xcode

With only the Command Line Tools, `install.sh` builds `metal-shim.swift` into
`target/metal-shim` and puts it in `PATH` as `metal` and `metallib` for the
port's tools. The stand-ins compile with the Metal compiler macOS itself
carries (the one `newLibraryWithSource` uses) and write each `.metallib` as a
serialized binary archive, which loads with `newLibraryWithURL` and carries the
kernels' AIR. They take only options that compiler honours exactly;
`-ffp-contract=off` becomes `#pragma clang fp contract(off)`, which stops
fusing the same way on the GPU. The full models' passes need `-O0`, which it
has not, so only **Lite** and **Lite, pixelization fix** are made and checked;
a full model chosen later falls back to MetalFX temporal. `install.sh` clears
xcrun's tool cache before and after, so nothing else takes the stand-ins for
Xcode's `metal`. Installed this way on a 16 GB base M6 (macOS 27.2), both Lite
modes passed `smoke.sh`.

The port's own app (FSR 4 for CrossOver) keeps its files in
`~/Library/Application Support/fsr4-native-macos`, which is where this script
put the release before. A v3.2 release there is still used. Any other version
there is the app's: it is left alone, and the release goes to WinMac's own
folder above. If every model fails its check the script stops with the reason
and builds no bridge.

Keep the runtime folder where it is: the graphs name it by its full path, and
the bridge reads its `src` and `build` at run time. The script notes the folder
in `target/metal-fsr4/fsr4-root`, where the launchers and the updater read it;
a `WINMAC_FSR4_ROOT` in front of a launcher still wins. No installer of the port
runs and no subprocess is started from the game.

## Running the game with it

```sh
WINMAC_FSR4=1 tools/macos/repro-native.sh "/path/to/<the game's executable>.exe"
```

`repro-native.sh` picks `target/metal-fsr4` when `WINMAC_FSR4` is `1` or `412`
and that bridge is built. Frame generation keeps its usual setting: it takes
the same depth and motion as before and FSR 4's picture, and has been played
that way on a 24 GB M5 Pro. Without
the bridge it says so and MetalFX temporal upscales as before. An explicit
`BRIDGE_DIR` or `WINMAC_METAL_DLL` still wins.

On M5, WinMac.app asks for FSR 4 Lite by default, so it is used as soon as it
is installed; **Graphics → Upscaler** lists the modes below and the MetalFX
choices. On M1 to M4 FSR 4 is experimental: MetalFX temporal stays the default
and the same menu lists the FSR 4 modes, marked experimental, for you to
choose. If FSR 4 cannot start there, MetalFX temporal upscales.

FSR 4 takes MetalFX temporal's place on the title's own FidelityFX upscale,
with the same color, depth, motion and jitter, at whatever render size is set
(`WINMAC_UPSCALER_MODE`; Balanced by default). The graphs are for 1920 × 1080
output. A run that uses it logs `winmac_metal: first FSR 4 frame encoded
<render size> -> 1920x1080`; a frame the adapter refuses logs
`winmac_fsr4: fallback (<reason>)` and MetalFX temporal upscales it.

### Modes (`WINMAC_FSR4_MODE`)

| Mode | In WinMac.app | What runs |
|---|---|---|
| `lite` (default) | FSR 4 Lite | FSR 4.1.2 INT8 Lite |
| `lite-pixfix` | FSR 4 Lite + pixel fix | The same with the port's pixelization fix: a wider filter where history is rejected |
| `full` | FSR 4.1.1 full model | The larger FSR 4.1.1 network with the port's fast pre and post math |
| `full-exact` | FSR 4.1.1 full, exact math | The same network with exact math |
| `full-lossy` | FSR 4.1.1 full, lossy | The 4.1.1 network with the port's lossy coefficients, which runs it on fewer frames |

All five passed `smoke.sh` and encoded the game's frames at 1120 × 624 to
1920 × 1080 on a 24 GB M5 Pro with no fallback and no GPU error. Their
pictures and speeds have not been compared; in those short starts Lite held
about 29 to 30 fps and the full models 26 to 29. The port's other profiles
(Lite Lossy, Lossy 2) need weights it downloads separately and are not set up.

What Lite does to the picture, from play on that Mac at Balanced: overhead
wires stay whole while the camera moves, where MetalFX temporal breaks them
into dashes (each 1120 × 624 frame holds well under half of a wire). It draws
them thinner than MetalFX does.

The pikandchute crossover-v4.8 port, which `build.sh` also recognises, and a
Series X route to this path are not set up here.

The smoke test requires both graphs
`build/fsr412_1080_di1_lm1_jm0_cs0_ae0_o1_up0_pc1_v3` and
`build/fsr412_1080_di1_lm1_jm0_cs0_ae1_o1_up0_pc1_v3`, the native weights and
parameters in `build/fsr412_native_1080`, and the initializer recorded in
`bindings.json`. Its absolute path must resolve. A game needs its own matching
variant for the output tier, depth convention, motion-vector flags and exposure.
Metal compiles helper and neural shaders on the first frame and verifies the
MPP layout. That first frame can stall. Incomplete caches, invalid inputs or an
unsupported GPU return zero so the caller can use its existing scaler. An
asynchronous GPU failure disables this adapter for subsequent frames.

## Temporal contract

`build.sh ROOT OUTPUT.o` generates `winmac_fsr4.h` beside the object.
Link with libc++, Foundation, Metal and MetalFX. Both entry points encode
onto a retained, uncommitted command buffer. The caller submits it and
preserves queue order. Provide a fence if the bridge uses untracked textures.

* `winmac_fsr4_encode` takes the already configured MetalFX scaler and WinMac
  flags. A reactive mask requests the original path to preserve its effect.
* `winmac_fsr4_encode_frame` takes a stable stream identity, source textures
  and explicit metadata. Supply linear scene color before temporal filtering
  and before the HUD, matching depth with the correct reversed-Z flag, and
  signed motion vectors. The tested inputs are RGBA16Float, R32Float and
  RG16Float. Use a separate shader-writable RGBA16Float output. All textures
  are single-sample 2D with active content at the origin.
* Scaled motion is previous position minus current position in pixels, with
  positive Y down. Supply the actual projection jitter in input pixels,
  independently of whether it is present in motion. Pass the correct
  pre-exposure and either a 1×1 exposure texture, automatic exposure, or
  neutral exposure if the scene uses unity. The tested graphs use
  render-resolution motion without jitter, reversed depth and either manual
  or automatic exposure. When the game requests automatic exposure the
  adapter ignores the fallback's neutral 1×1 texture.
* The adapter stages floating-point HDR color in the runtime's region copy.
  An integer exponent check replaces non-finite channels with zero before
  exposure reduction and history updates. The original texture is read-only.
  RGBA16Float input uses RGBA16Float scratch. Other floating-point inputs
  use RGBA32Float. The same fence and barriers cover the region copy.
* Set reset for a camera cut. Call `winmac_fsr4_invalidate()` when a frame is
  skipped. Reset the original scaler's history when returning to it. One
  temporal stream is cached at a time.

An existing spatial upscale draw and its dimensions alone cannot establish
the temporal inputs. Verify depth, velocity, jitter and exposure at the scene
resolve before adding any draw-specific dispatch. The wrapper only processes
frames explicitly submitted by the bridge. Check for an encoded variant
ending in `int8-mpp` (M5) or `int8-simd` (M1 to M4) and a successful command
completion when testing a title.

## Test coverage

On an Apple M5 Pro, the synthetic test produced six finite 1920×1080 outputs
from a 1280×720 input with dark and bright reference patches. Two direct
frames exercise a reset followed by history with alternating jitter. A third
uses the bridge's MetalFX entry with a separate stream. A fourth exercises
the automatic exposure graph (`ae1`) requested by the game, even when the
fallback uses a unit exposure texture. The fifth injects a pixel with
infinities and a NaN and verifies that the input is unchanged. The sixth
checks the following frame with history. The probe checks both patches and
initializes the destination to NaNs before each dispatch.
All five modes also pass it on an Apple M3 Max with the simdgroup kernels.
There, 1120×624 to 1920×1080 took 2.1 ms of GPU time a frame with Lite and 3.9
to 4.3 ms with the full models, against 0.4 ms for MetalFX temporal. M1, M2 and
M4 have not been run; expect more on chips with fewer GPU cores.
Deliberately invalid requests log fallback messages. A successful run ends in
`PASS`. The functional test establishes neither in-game routing nor a speedup.

## Provenance

The port's [runtime header](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/blob/e9d12070dd9b81dc7ec1725368c71a4d3859a108/src/fsr411_runtime.h)
and [Lite session loader](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/blob/e9d12070dd9b81dc7ec1725368c71a4d3859a108/src/fsr412_session.inc)
carry MIT notices. Preserve applicable notices when distributing builds.
The `fsr411` namespace is shared by the port's 4.1.1 and 4.1.2 code. This
adapter explicitly selects the 4.1.2 Lite model and native backend.

The [upstream model importer](https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/blob/e9d12070dd9b81dc7ec1725368c71a4d3859a108/tools/fsr412_import_model.py)
identifies a separate AMD driver data source. The runtime verifies the
27,392-byte common Lite initializer against SHA-256
`4b9898da719dc2dca5dc45fd71dec5f80bdb9886a580fe3038af59efe637d55e`.
Check applicable rights separately for the driver data and generated graphs.
Keep the provider, weights, compiled shaders, generated objects and any game
content outside source control.
