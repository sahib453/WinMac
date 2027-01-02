#!/bin/sh
# Starts the title with the launcher's default settings (see README.md).
# Usage: tools/macos/play-main-mac.sh <the title's executable> [more winmac arguments]
# Any switch you set yourself before running this wins over the defaults below.
[ -n "$1" ] || { echo "usage: $0 <the game's executable>" >&2; exit 2; }
exe="$1"; shift
# WINMAC_CONSOLE picks the console profile, as it does for repro-native.sh; a --console argument wins over it.
_console=${WINMAC_CONSOLE:-}
for _arg do case "$_arg" in --) break ;; --console|--console=*) _console= ;; esac; done
[ -z "$_console" ] || set -- --console "$_console" "$@"
# Log WinMac, macOS, and Mac hardware info up front so early failures (e.g. Wine/prewarm) still identify the host.
_banner_dir=$(dirname "$0")
[ -f "$_banner_dir/host-banner.sh" ] && sh "$_banner_dir/host-banner.sh" "$_banner_dir/../.." >&2 || true
# A macOS path (/Users/...) becomes the Z: drive path Wine gives the same file.
case "$exe" in /*) exe="Z:$(printf '%s' "$exe" | tr '/' '\\')" ;; esac
# The BCPack tables file (WINMAC_BCPACK_TABLES, docs/tuning.md) the same way.
case "${WINMAC_BCPACK_TABLES:-}" in /*) WINMAC_BCPACK_TABLES="Z:$(printf '%s' "$WINMAC_BCPACK_TABLES" | tr '/' '\\')"; export WINMAC_BCPACK_TABLES ;; esac
d() { eval "[ -n \"\${$1+x}\" ]" || export "$1=$2"; }
# CrossOver Wine's msync: events and waits through Mach semaphores in the process instead of a round trip to the
# wineserver each. The title wakes its job threads thousands of times a frame, which
# keeps the wineserver busy and costs the title processor time (seen on a 16 GB M5). WINEMSYNC=0 turns it off. A wineserver already running without it refuses a process with it: quit Wine
# (wineserver -k) first.
d WINEMSYNC 1
# The render scale is independent of lighting and the final output size.
# An empty launcher value also means Balanced (58%). Keep explicit overrides.
export WINMAC_UPSCALER_MODE="${WINMAC_UPSCALER_MODE:-balanced}"
# Read the native Metal lighting mode before applying the stand-in defaults.
# RAYS=0 selects the stand-ins even with local tracing shaders installed.
# RAYS=1 traces by the title's own ray programs, translated as Metal ray queries: no shader files are needed.
# WINMAC_SHADERS_DIR=<folder> gives replacement shaders of your own (tools/macos/rays.sh).
# RAYS=hybrid uses both builders and leaves one screen-probe pass in compute; it needs such a folder.
# A folder given changes the launcher's default to RAYS=1.
# RAYS=compute needs no tracing replacements (tools/macos/rays-compute.sh): the console's builder
# and the title's own ray programs run as translated compute, with no Metal ray queries.
rays_default=0
if [ -n "${WINMAC_SHADERS_DIR:-}" ] || [ -n "${WINMAC_SHADER_REPLACE_DIR:-}" ]; then
  rays_default=1
fi
if [ "${WINMAC_GPU:-}" = metal ]; then
  case "${RAYS:-$rays_default}" in
    0)
      lighting="stand-in (RAYS=0)"
      if [ -z "${RAYS:-}" ]; then
        lighting="stand-in (default). Use RAYS=1 for hardware rays."
      fi ;;
    compute)
      . "$(dirname "$0")/rays-compute.sh"
      lighting="compute (RAYS=compute)" ;;
    *)
      . "$(dirname "$0")/rays.sh"
      # With no replacement, the title's ray programs must trace by their translation.
      if [ -z "${WINMAC_SHADER_REPLACE:-}" ]; then
        case "${RAYS:-}/${WINMAC_RAY_QUERIES:-0}" in
          hybrid/*|*/0)
            echo "play-main-mac.sh: this lighting needs tracing shaders: give a folder with WINMAC_SHADERS_DIR=<folder>, or use RAYS=1 or RAYS=compute." >&2
            exit 1 ;;
        esac
      fi
      lighting="hardware"
      if [ "${RAYS:-}" = hybrid ]; then lighting="hybrid"; fi ;;
  esac
  echo "play-main-mac.sh: selected lighting: $lighting" >&2
fi
d WINMAC_PATCH_MASKED all;        d WINMAC_FAULT_TRACKING 1
d WINMAC_HALVES_LOCAL 1;          d WINMAC_HALVES_SHARED_LDS 1
d WINMAC_HALVES_EXCHANGE 1;       d WINMAC_HALVES_WALK 1
d WINMAC_GUARD_LOOKUP 1;          d WINMAC_AMBIENT estimate
# Reuse reciprocals in both estimated lighting passes. Set either to 0 for original rounding.
if [ "${WINMAC_GPU:-}" = metal ] && [ "$WINMAC_AMBIENT" = estimate ]; then
  d WINMAC_METAL_AMBIENT_RECIP 1; d WINMAC_METAL_AMBIENT_SHADE 1
  # The bridge keeps 8x8 groups if the shading pipeline cannot dispatch 1024 threads.
  d WINMAC_METAL_AMBIENT_LARGE_GROUPS 1
  d WINMAC_METAL_AMBIENT_DEPTH_CACHE 1
  d WINMAC_METAL_AMBIENT_UNROLL 1
fi
d WINMAC_MAPDATA_BUDGET 40;       d WINMAC_COPY_ORDER split
d WINMAC_BATCH_CLAMPS 1
# The switches that name the title's shader programs (WINMAC_UAV_SIZE_LEVEL0, WINMAC_HALVES_WHOLE_WAVE_LDS,
# WINMAC_TEXTURE_BACK) take their defaults from the title profile's [shaders]
# (crates/winmac-gpu/src/title_defaults.rs); one set here wins.
d WINMAC_HEAP_LOCKS 1;            d WINMAC_HEAP_SYNC_THREADS 4
d WINMAC_ASYNC_SUBMIT 1;          d WINMAC_ASYNC_PREWARM 1
d WINMAC_ASYNC_HEAP_SYNC 1;       d WINMAC_ASYNC_SIGNALS 1
d WINMAC_ASYNC_SETTLE_ALL 1;      d WINMAC_ALIAS_BUFFERS 1
d WINMAC_CENSUS_FAST 1;           d WINMAC_CENSUS_BATCH 1
d WINMAC_SHADER_OPT 64;           d WINMAC_AMBIENT_FLOOR 0.22
d WINMAC_AMBIENT_SETTLE 800,12
d WINMAC_PLACED_TWIN 1;           d WINMAC_AMBIENT_REFLECT_FLOOR 0.15
d WINMAC_SKIP_PIPELINES '';      d WINMAC_HALVES_WHOLE_WAVE 1
d WINMAC_ALPHA_LIGHT 0;          d WINMAC_RAY_SKIP activate,shadow
d WINMAC_NULL_PAGE 1
# Native ARM64 Wine (patches-wine12/ntdll-free-space-no-wait.patch): a question for a disk's free space waits 250 ms at
# most for macOS, which at times took more than a minute while the world loaded. Applies to every Apple family;
# measured on an M4 Max (family 9) only. 0 waits without a limit, as Wine does.
if [ "${WINMAC_WINE_ARM64:-0}" = 1 ]; then d WINMAC_FREE_SPACE_FIX 1; fi
d WINMAC_METAL_BC_CASTS 1
d WINMAC_DSTORAGE_ORDER 1
d WINMAC_AMBIENT_SKY 0.36,0.01,0.4
d WINMAC_HEAP_SYNC_FAST 1;       d WINMAC_EXPOSURE_REALTIME 1
# Constant buffer views and placed views are named whole in their records, with no table lock, on which
# the threads that create views waited for each other (Apple family 10).
d WINMAC_VIEW_INLINE all
# Four programs share group memory between the halves of a wave and need waits a console wave does not: without them the
# brightness grid gets random wrong values. Empty turns it off.
d WINMAC_HALVES_LDS_ORDER 9809b8d965b04935,a2f1004f8d6d7aad,bdf438d5731d36cc,fd46520032208bed
d WINMAC_HALVES_LDS_ROUNDS 1;     d WINMAC_PLACED_AT_ONCE keep
d WINMAC_INPUT_LATCH 1;           d WINMAC_INPUT_REFOCUS 1
# PC keyboard and mouse controls: click the window to capture the mouse for the camera, left / right click are the
# triggers, F6 or Option+Esc gives the cursor back. The settings menu's Controls page (F10) sets the mouse speed.
# WINMAC_KEYMAP=xbox restores the pre-PR #21 layout, including F8 and separate controller slots.
# WINMAC_KEYMAP=playstation is the launcher's PlayStation layout: the PC keys with PlayStation prompts.
if [ "${WINMAC_KEYMAP:-}" = playstation ]; then export WINMAC_KEYMAP=pc; d WINMAC_PROMPTS playstation; fi
d WINMAC_KEYMAP pc
# Keep keyboard and mouse available when a controller connects.
if [ "$WINMAC_KEYMAP" = xbox ]; then d WINMAC_ONE_PAD 0; else d WINMAC_ONE_PAD 1; fi
# The title looks at the controller as late as it can without the GPU having to wait for the picture, so that what is
# pressed is on the screen sooner (tools/metal/bridge/anti-lag.h). All Apple families. 0 turns it off, F10 as well.
d WINMAC_ANTI_LAG 1
d WINMAC_INPUT_WATCH 1;           d WINMAC_STICK_DEADZONE 0.15
d WINMAC_TIME_STEP_MAX 0.25;     d WINMAC_DESCRIPTOR_AS_DATA 1
d WINMAC_PAD_REARM 1;            d WINMAC_PAD_RUMBLE 0
d WINMAC_SLOT_STEPS batch;       d WINMAC_QUAD_SWAP 1
d WINMAC_VETTED_PAGES 1;         d WINMAC_WATCH_RUNS 1
# A lighter world: half the title's crowd and traffic densities, and the distance its world's detail is drawn to at
# 0.7 of the title's own. Fewer people and vehicles, and far things appear later. 1 for each gives the title's own
# back (a density at 1 still has its getters detoured); empty places nothing.
d WINMAC_CROWD_DENSITY 0.5;      d WINMAC_TRAFFIC_DENSITY 0.5
d WINMAC_DRAW_SCALE 0.7
# Presses Enter on the first screens (20, 30 and 40 s in). Set WINMAC_KEYS= to turn it off.
d WINMAC_KEYS 20:Enter,30:Enter,40:Enter
# Series S profile (--console series-s): show the world's plane, with the subtitles drawn over it.
case " $* " in *series-s*) d WINMAC_PRESENT_PLANE 0; d WINMAC_PRESENT_COMPOSITE 1;; esac
# Native Metal (WINMAC_GPU=metal). On Macs with 32 GB or less: empty Metal heaps go back once the device holds more
# than 45% of the Mac's memory, and memory is logged every 5 s.
if [ "${WINMAC_GPU:-}" = metal ]; then
  # Wine can wake the spatial mixer before a full period fits in its buffer.
  d WINMAC_AUDIO_STEADY 1
  # Native ARM64 Wine can also hand the title a period over 768 frames, which its own sound buffer never gets
  # through: the picture stands still and the title ends itself half a minute later (a headset in a call, an output at
  # 44.1 kHz). Such a period is set back to 10 ms; up to that length nothing changes. On for every Apple family, as
  # nothing in it depends on the GPU; measured on family 10 (M5 Max) only. 0 turns it off.
  d WINMAC_AUDIO_MAX_PERIOD 768
  # Native ARM64 Wine (WINMAC_WINE_ARM64=1): a 20 ms reserve in front of CoreAudio for the title's output stream
  # (coreaudio-underrun-cushion.patch). The stream holds one period, so one late wake under a busy CPU was heard
  # as a dropout. Measured on Apple family 10 only (24 GB M5 Pro, 19 Dec 2026, FSR 4, hardware rays): 3 underruns in
  # 8.9 minutes played and no stutter heard; not compared with 0 in the same session. It adds 20 ms of latency.
  # Rosetta keeps Wine's own behaviour. 0 turns it off.
  if [ "${WINMAC_WINE_ARM64:-0}" = 1 ]; then d WINMAC_AUDIO_CUSHION_MS 20; fi
  # The title's mixer and the audio decoders ahead of other threads, and the process above other programs. With
  # other programs busy on every core (60 busy processes on a 15-core M5 Pro) the mixer made 90 to 150 of its
  # 187.5 blocks a second, heard as stutter, with either switch alone 95 to 165; with both it kept 186 to 188. With
  # nothing else running they change nothing. 0 turns each off.
  d WINMAC_AUDIO_PRIORITY 1
  d WINMAC_PROCESS_PRIORITY 1
  # The title's Sleep without Wine's yield: with every core busy the yield held the mixer's pacing thread back for
  # 10 ms at a time and the sound stuttered (docs/tuning.md). 0 gives Wine's own Sleep back.
  # Native ARM64 Wine (WINMAC_WINE_ARM64=1) takes `audio`: the title's audio threads only. With every thread's
  # timed sleep changed (1) the mixer made its 187.5 blocks a second in under half of the 2.5 s windows of an idle
  # run and the sound stuttered; with `audio` or 0 it kept them. Measured on Apple family 10 only (24 GB M5 Pro,
  # 19 Dec 2026, FSR 4, hardware rays, 240 to 300 s idle in the city, mixer below 187 in: 1 58 of 117 and 64 of
  # 100 windows, 0 5 of 93, audio 2 of 93; Rosetta with 1 0 of 114). Rosetta keeps 1.
  if [ "${WINMAC_WINE_ARM64:-0}" = 1 ]; then d WINMAC_SLEEP_DIRECT audio; fi
  d WINMAC_SLEEP_DIRECT 1
  # Merge larger batches under backlog and reuse unchanged encoder bindings.
  d WINMAC_PACKET_WINDOW 1
  d WINMAC_BIND_REUSE 1
  # Off unless set: WINMAC_METAL_NATIVE_SAMPLES=1 leaves compute shaders' biased samples to Apple's converter (the
  # rewrite as gradient samples, WINMAC_BIAS_AS_GRADIENTS, is for D3DMetal, and its DerivFineX/Y are wrong where compute
  # threads are not quads and across a cube's faces) and the bridge keeps the converter's sample-NaN-to-zero flag on
  # Apple 10. This is a launcher default rather than a change in crates/winmac-gpu/src/shader_cache.rs, whose source is
  # part of the translation cache's key. WINMAC_BIAS_AS_GRADIENTS=1 still overrides.
  [ "${WINMAC_METAL_NATIVE_SAMPLES:-}" = 1 ] && d WINMAC_BIAS_AS_GRADIENTS 0
  mem=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  if [ "$mem" -gt 0 ] && [ "$mem" -le 34359738368 ]; then
    d WINMAC_METAL_BUDGET_GB "$(awk -v m="$mem" 'BEGIN{printf "%.1f", m/1073741824*0.45}')"
    d WINMAC_METAL_MEMLOG 1
    # No mip level is left out. With the two finest levels left out, characters' skin showed coloured noise where the
    # title copies skin parts into textures missing those levels. It fits in memory with WINMAC_MIPS_ON_CARD,
    # WINMAC_METAL_ALIAS_SHARE and WINMAC_PAGER_ARENA (11.6 GiB on the device). 2 puts the old setting back.
    d WINMAC_METAL_TEX_MIP_DROP 0
  fi
  # Runs of 128 or more compute dispatches go to a concurrent encoder (lowest 5 s windows from about 10 to 16 fps on a
  # 24 GB M5 Pro; 128 beat 256 by 0.5 fps, 512 was worse). 0 turns it off.
  d WINMAC_METAL_CONCURRENT_RUN 128
  # App Nap off for the title's process alone (a process activity in the Metal bridge): runs that App Nap caught fell
  # from 25.7 fps to 18-23 fps. 0 turns it off.
  d WINMAC_METAL_NO_APP_NAP 1
  # Typed-view shadows packed into 4 MiB slabs instead of a 64 KiB buffer each: unpacked they grew about 50 MiB a minute
  # until command buffers ran out of memory at ~40 minutes; packed, the buffer heaps stay flat. 0 turns it off.
  d WINMAC_METAL_SHADOW_SLABS 1
  # Those shadows are copied again from title memory before each submission, so the title's per-frame typed data does
  # not freeze (vehicles' headlamps flashed every other frame without it). "spans" copies them with one read for each
  # run of shadows lying close together instead of one system call a shadow: in scenes with more than 10,000 shadows
  # the copy a shadow at a time took most of the frame on the render thread; with spans the frame stays
  # GPU-bound (Apple family 10). 1 copies a shadow at a time, 0 turns it off.
  # "shown" (11 Dec 2026): as spans, for the shadows a heap slot still shows and no others; one no slot has shown for
  # 256 frames is let go. The title makes one new shadow a frame and never views it again, so spans read ever more of
  # them in a long session; shown reads about ten.
  d WINMAC_METAL_SHADOW_REFRESH shown
  # Entries of buffer views (constant, table and placed) are kept by record on each recording thread while no wrap
  # moves, in place of being made again for every use. 0 turns it off.
  d WINMAC_METAL_BUFFER_CACHE 1
  # Route lookups and GPU page-table entries inside multi-wrap owned spans through the canonical owned MTLBuffer
  # (WINMAC_METAL_CANONICAL_SPANS=1, #235, meant to fix close-up foliage and geometry popping in and out) is left
  # off: with it, the water shows sharp black squares for a frame at a time (64x64 render pixels each, one 64 KiB
  # page of a 16-byte format; at the first view of open water, swimming and on boats). 18 Dec 2026, M5 Pro 24 GB,
  # standard settings, one switch per run: still there at Quality render size, with WINMAC_FSR4=0, with RAYS=0, with
  # WINMAC_METAL_SERIAL_COMPUTE=1, with WINMAC_METAL_ALIAS_SHARE=0, and with every lazy step resident from the start;
  # gone with WINMAC_METAL_LAZY_RESIDENCY=0 (no 32 MiB steps, so no multi-wrap spans) and gone with this off alone.
  # =1 puts it back for testing.
  # d WINMAC_METAL_CANONICAL_SPANS 1
  # Commit before meshlet culling reads the indirect group count. Waiting as well can
  # stop distant scenery blinking on M3 Max, but costs frame time on M5 Pro.
  # An explicit WINMAC_DRAIN_BEFORE (including empty) takes precedence.
  if [ "${WINMAC_WAIT_FOR_CULL:-0}" = 1 ]; then
    d WINMAC_DRAIN_BEFORE 4fb41636
  else
    d WINMAC_DRAIN_BEFORE 4fb41636:cut
  fi
  # The depth pyramid build 2dc60219 reads its 3x3 taps as minimum gathers of
  # 2x2 texels, so an occluder no longer hides objects behind thin gaps.
  d WINMAC_CONSERVATIVE_HIZ 1
  # New allocations go on a pending list instead of waiting on the residency lock a commit holds, and commits run on a
  # background thread, so recording threads no longer wait for that lock. 0 turns them off.
  d WINMAC_METAL_RESIDENCY_QUEUE 1
  d WINMAC_METAL_ASYNC_RESIDENCY 1
  # The residency set is not attached to the queue but made resident after each commit. Attached, once the set passes
  # half its wired limit the driver unwires and rewires 8 to 12 GiB at submissions, 100 to 240 ms with the GPU idle.
  # Detached, 0.4 to 1.7 GiB more stays wired. 0 turns it off.
  d WINMAC_METAL_RESIDENCY_DETACH 1
  # Shared buffer heaps of 32 MiB in place of 256. A new heap is wired when the set is committed, on the submit thread or
  # with its lock held, and the frame waits, the longer the larger the heap (Apple family 10). Other families are not
  # measured. The 16gb set has 64: on a 16 GB M5 Air 32 cut the waits too, and ran slower.
  # The default is set below, where the GPU's family is known (family 9 keeps 256).
  # Title commits of 64 MiB or more are wrapped as 32 MiB steps made resident only once used, so memory the title
  # commits and never writes is not wired. 0 turns it off.
  d WINMAC_METAL_LAZY_RESIDENCY 1
  # Compute dispatches overlap until the title's own barrier (WINMAC_METAL_SERIAL_COMPUTE=0, set with the other
  # barrier defaults below, with a targeted barrier after the exposure histogram clear). An older default here,
  # `direct` (a barrier wherever a direct dispatch changes the pipeline), was set first and so kept the later 0 from
  # ever taking effect outside the m4max-seriesx set. Measured on Apple family 10 only.
  # WINMAC_METAL_SERIAL_COMPUTE=direct is the
  # order before, 1 the oldest (`pipeline` showed wrong exposure).
  # Picture fixes: a mesh record of (n, 0, 0) runs as (n, 1, 1), integer targets are cleared as D3D clears them, the
  # depth plane is copied between D32_FLOAT_S8X24 and D32_FLOAT, a refused wrap is tried again, and a pipeline Apple's
  # compiler service dropped is made once more.
  d WINMAC_METAL_MESH_N00 1
  d WINMAC_METAL_INT_CLEARS 1
  d WINMAC_METAL_DEPTH_PLANE_COPY 1
  d WINMAC_METAL_WRAP_RETRY 1
  d WINMAC_METAL_COMPILE_RETRY 1
  # EXEC of a wave64 program run as two halves is balloted where it is written. The shader cache keys on it: the first
  # sessions with it translate every program again.
  d WINMAC_HALVES_EXEC_BALLOT 1
  # Stalls: a use waits 12 to 100 ms for a new pipeline and is then left out for the frame instead of holding it up to
  # half a second; held GPU work is tested every millisecond; AMD-only instructions are rewritten at their first trap;
  # a DirectStorage read that needs no staging starts ahead of one that waits for it.
  d WINMAC_LIVE_BUDGET 1
  d WINMAC_METAL_HELD_POLL 1
  d WINMAC_REWRITE_TRAPS 1
  d WINMAC_DSTORAGE_UNSTAGED 1
  # Write faults: a write to a 4 KiB page of a guarded block that no tracker's bytes lie on opens that page alone, and a
  # texture's tracker covers only the levels uploaded, which leaves fewer write faults. A texture that stays coarse or
  # stale would be these: 0 to rule out.
  d WINMAC_WATCH_SUBPAGES 1
  d WINMAC_METAL_TRACK_LEVELS 1
  # Eight recording threads for the title's render phases instead of five (turns the title's async compute off), for
  # frames in which the camera swings.
  d WINMAC_SUBRENDER_WORKERS 8
  # A render target the title did not make for unordered access gets no shader write ahead of need, which lets an Apple
  # GPU compress it losslessly. 0 turns it off.
  d WINMAC_METAL_RT_COMPRESS 1
  # Apple's MetalFX temporal scaler in place of the title's FidelityFX upscaler. It needs Wine's loader signed, which
  # winmac.sh does; unsigned it falls back to MetalFX spatial. 0 gives the title's own upscaler back; spatial and
  # bilinear are the others.
  d WINMAC_FIDELITYFX_METALFX temporal
  # An output that is not 16:9 (WINMAC_OUTPUT=1728x1080, the 16:10 of a MacBook screen) goes through the ultrawide
  # patches, which leave the title on its own upscaler: no MetalFX or FSR 4, and so no frame generation. The upscaler
  # above is asked for there too. WINMAC_UPSCALER=own gives the title's own back.
  # The Series X profile (--console series-x) picks the title's own upscaler as well, at every output size, so it is
  # asked for there by the same rule: without it Series X had no MetalFX, FSR 4 or frame generation unless
  # WINMAC_UPSCALER=metalfx was typed. Played on Apple family 10 (M5 Pro) at 2560x1440.
  case " $* " in *series-x*) [ "$WINMAC_FIDELITYFX_METALFX" != 0 ] && d WINMAC_UPSCALER metalfx;; esac
  case "${WINMAC_OUTPUT:-}" in
    *[!0-9x]*|x*|*x|*x*x*) ;;
    *x*)
      if [ "$WINMAC_FIDELITYFX_METALFX" != 0 ] && [ $((${WINMAC_OUTPUT%x*} * 9)) -ne $((${WINMAC_OUTPUT#*x} * 16)) ]; then
        d WINMAC_UPSCALER metalfx
      fi ;;
  esac
  # Let MetalFX compute per-frame exposure from the HDR scene so bright noon skies do not clip and daytime shade keeps
  # its contrast (safe now that ambient_keep and ambient_hold sanitize outlier radiance spikes). 0 restores fixed 1.0.
  d WINMAC_METALFX_AUTO_EXPOSURE 1
  # MetalFX frame interpolation: a frame made between every two the title presents, from the temporal upscale's depth and
  # motion vectors (macOS 26 or later; needs WINMAC_FIDELITYFX_METALFX=temporal). A fast pan shows streaks at the edge of
  # made frames, and the real frame is shown half a frame later. 0 turns it off.
  # Only a caller-supplied switch takes precedence over settings.ini.
  export WINMAC_METALFX_FG_EXPLICIT="${WINMAC_METALFX_FG:+1}"
  [ -z "${WINMAC_REDSTONE_FG:-}" ] || export WINMAC_METALFX_FG_EXPLICIT=1
  d WINMAC_METALFX_FG 1
  # A picture of the window is drawn to again only when the screen has let go of it: in full screen it was read half drawn, as bars of magenta. 0 turns it off.
  d WINMAC_WINDOW_HOLD 1
  # And its memory is not compressed, for the moment in which macOS changes how it shows the window and nobody can wait in time. 0 turns it off.
  d WINMAC_WINDOW_PLAIN 1
  # After the GPU gave up a picture, the ones behind it wait until they are drawn, and a failed one is not shown. 0 turns it off.
  d WINMAC_HIDE_FAILED_PICTURES 1
  # AMD Redstone at 2x notices within seconds that its frames reach the screen sooner, as in full screen. 0 turns it off.
  d WINMAC_FG_SOONER 1
  # A wrap that overlaps no other is added without the lock that every heap slot built on a recording thread reads,
  # and on which those threads stood. 0 turns it off.
  d WINMAC_METAL_WRAP_FAST 1
  # The settings menu over the title (F10, or a pad's View and Menu buttons together), saved as settings.ini beside the
  # saves: MetalFX upscaler, frame generation, window scaling, frame-rate counter and the title's own graphics settings,
  # changed while it runs. With nothing set in the file it changes nothing. 0 turns it off.
  d WINMAC_SETTINGS_MENU 1
  # A render target the title gave up at its frame reset is released once nothing has looked it up for 300 frames, no
  # texture of its size stands at its memory and nothing else holds it. Without it targets from before a reset (a
  # settings change that "resets") stay beside the new ones: render-target heaps 1.76 -> 3.1 GiB at each reset. 0 turns it off.
  d WINMAC_METAL_TARGET_EVICT 1
  # The same for a render target the title released at any time, not only at a frame reset (nothing marks a reset, so
  # without it no target went): cutscenes and new areas left theirs behind, 1920x1088 targets 6 -> 19 alive in 75 min
  # of Series X; with it 65 targets (319 MiB) went in 31 min and render-target heaps stayed at 0.69 GiB. Played on
  # Apple family 10 (M5 Pro) only. 0 turns it off.
  d WINMAC_METAL_TARGET_EVICT_ANY 1
  # Overhead wires drawn again at output resolution after the upscale: the title draws them with conservative
  # rasterization, which Apple GPUs lack, so they came out thin and broken (dotted against the sky) with MetalFX and
  # FSR 4 alike; with it they are solid, anti-aliased lines. Played on Apple family 10 (M5 Pro) only. 0 turns it off.
  d WINMAC_WIRE_OVERLAY 1
  # The title's own wires stay out of the scene where the overlay draws them. Left under it as broken lines at render size
  # they gave dark dots that crawl along the wires in motion, most at small sizes (#797, 1728x1080 on an M4 Pro). SPREAD
  # draws a wire at nine heights of a pixel, so a nearly level one does not change its weight in steps. 0 turns each off.
  d WINMAC_WIRE_OVERLAY_ONCE 1;     d WINMAC_WIRE_OVERLAY_SPREAD 1
  # The wires glide from one row of pixels to the next instead of in steps (32 soft draws a wire), are no darker against an
  # HDR sky than their width gives, and reach leaves and trunks without a gap: they stay whole in motion. Played on Apple
  # family 9 (M3 Max) and family 10 (M5 Pro); not on families 7 and 8, and the GPU time is not measured.
  # SMOOTH=0, KNEE=1 and EDGE=0 bring the old ones back.
  d WINMAC_WIRE_OVERLAY_SMOOTH 1;   d WINMAC_WIRE_OVERLAY_KNEE 4;   d WINMAC_WIRE_OVERLAY_EDGE 1
  # Near clouds tell the upscaler and frame generation where they were: the title's motion picture has only the turn of
  # the camera for the sky, so a cloud flown past was looked for in the wrong place and flickered. Every Apple family; not
  # yet played on any. Changes no shader. 0 turns it off.
  d WINMAC_CLOUD_MOTION 1
  # Repair invalid motion with the title's camera, keeping valid vectors at depth edges.
  # The guard corrects outliers in generated frames when both rendered frames agree.
  # Only a caller-supplied switch takes precedence over settings.ini.
  export WINMAC_METALFX_FG_CLEAN_EXPLICIT="${WINMAC_METALFX_FG_CLEAN:+1}"
  d WINMAC_METALFX_FG_CLEAN 1
  d WINMAC_METALFX_FG_PRESERVE 1
  d WINMAC_METALFX_FG_GUARD 1
  # The frame generation set measured on a 24 GB M5 Pro (16 Dec 2026: hardware rays, FSR 4 Lite, 1920x1080, Balanced;
  # three live switches of frame generation, no GPU error and no one-second stall). Spacing aims the
  # real frame at half the smoothed render interval from actual presentation times (it acts from 46 ms a frame). Project
  # makes the in-between frame from motion and keeps the HUD: the bridge takes it on Apple family 10 GPUs only and
  # uses MetalFX interpolation elsewhere. Edge repairs depth and motion boundaries while projection falls back to
  # MetalFX in fast motion (it needs the guard above). 0 turns each off.
  # Spacing is on by default only on Apple family 10, where it was measured with projection. On an M4 Max (family 9,
  # MetalFX interpolation, #250) it held pacing at 50 ms / 20 fps for a whole session with 34.9 ms frames otherwise;
  # other GPUs keep it off unless WINMAC_METALFX_FG_SPACING=1 is set.
  # tools/macos/setup-arm64.sh alone makes no target/metal, only the ARM64 bridge's folder: the same program is in there.
  fg_family=0
  for fg_dir in metal metal-arm64; do
    fg_family=$("$(dirname "$0")/../../target/$fg_dir/gpu-family" 2> /dev/null) && break
    fg_family=0
  done
  if [ "$fg_family" = 1010 ]; then d WINMAC_METALFX_FG_SPACING 1; else d WINMAC_METALFX_FG_SPACING 0; fi
  # Passes over the screen make their pipelines when the title creates them, during loading, so that no frame of a first
  # drive waits for one. Applies to: Apple family 10, tried on an M5 Pro only. 0 turns it off.
  if [ "$fg_family" = 1010 ]; then d WINMAC_SCREEN_PASS_EARLY 1; fi
  # AMD Redstone, a second maker of generated frames beside MetalFX (WINMAC_REDSTONE_FG=1; tools/macos/redstone/README.md).
  # It is the default where the Neural Engine does its work: Apple family 9 and later under native ARM64 Wine, once Setup has
  # made and tested its networks for this output size. Everywhere else MetalFX is. A choice of the caller's or one saved with
  # F10 comes before both, and MetalFX steps in where Redstone cannot. The folder is named whenever it is there, so that F10 can choose it.
  # Its two networks may run on the Neural Engine on Apple family 9 and later if they were made for that (install.sh
  # --neural), which leaves the GPU less of the work; families 7 and 8 keep them on the GPU unless WINMAC_REDSTONE_NEURAL=1 asks for it. Only under native ARM64 Wine:
  # macOS gives the Neural Engine to no program under Rosetta. This only allows it: the networks are opened when Redstone is
  # chosen, here or in F10. WINMAC_REDSTONE_NEURAL=0 keeps them on the GPU.
  redstone_dir="${WINMAC_REDSTONE_ROOT:-${HOME:-}/Library/Application Support/WinMac/redstone}"
  if [ -f "$redstone_dir/redstone.json" ]; then
    d WINMAC_REDSTONE_ROOT "$redstone_dir"
    if [ "$fg_family" -ge 1009 ] && [ "${WINMAC_WINE_ARM64:-0}" = 1 ] && [ -d "$redstone_dir/neural" ]; then
      d WINMAC_REDSTONE_NEURAL 1
      # Not for whoever named a maker or turned the Neural Engine off, and not where its test failed on this Mac.
      if [ -z "$WINMAC_METALFX_FG_EXPLICIT" ] && [ "$WINMAC_REDSTONE_NEURAL" != 0 ] \
          && grep -q '"ok": *true' "$redstone_dir/neural/${WINMAC_OUTPUT:-1920x1080}/redstone.json" 2> /dev/null; then
        d WINMAC_REDSTONE_FG 1
      fi
    fi
  elif [ "${WINMAC_REDSTONE_FG:-0}" = 1 ]; then
    echo "AMD Redstone was asked for and is not set up: MetalFX makes the generated frames. Setup: sh tools/macos/redstone/install.sh" >&2
  fi
  # With 3x, 4x or a target: one made picture is left out when pictures have queued up at the display. Measured on Apple
  # family 10 (M5 Pro) only, so on there. 0 turns it off.
  if [ "$fg_family" = 1010 ]; then d WINMAC_METALFX_FG_CATCH_UP 1; else d WINMAC_METALFX_FG_CATCH_UP 0; fi
  # 64-bit image maxima and minima (the title's hair and alpha prepasses) as Metal's own texture atomics, which Apple
  # family 9 and later have, in place of locks in the shader. A thread at a held lock spins up to 4 million times: in a
  # crowd that was loading in, single GPU jobs of the hair raster took 130 to 450 ms (#366, #509, #512 look alike). The same saved
  # work 40,000 times on Apple family 10 (M5 Pro): locks 27 times over 50 ms, 362 at most; atomics never over 7, the
  # same picture. Families 7 and 8 keep the locks, and family 9 does again (next paragraph). 0 turns it off.
  if [ "${fg_family:-0}" -ge 1010 ] 2> /dev/null; then d WINMAC_NATIVE_ATOMICS 1; fi
  # The sun's shadow for every pixel, by the title's own programs for it: edges in the sun lose their teeth. On Apple
  # family 10 (M5, M6), where it costs little (an M6 is not measured). On the other families it comes with WINMAC_PRO_LOOK=1. 0 turns it off.
  if [ "$fg_family" = 1010 ]; then d WINMAC_FULL_SUN_SHADOWS 1; fi
  # Shorter speaker frames for a DualSense whose Bluetooth link proves too slow for full ones. Applies to: Apple
  # family 10 (M5, M6), measured on an M5 Pro only. The other families keep the full frames; 1 sends short ones there.
  if [ "$fg_family" = 1010 ]; then d WINMAC_DUALSENSE_BT_SHORT auto; fi
  # The 16 GB settings on Apple family 10 (M5): the threads a frame waits for go before storage and shader workers.
  # Measured on a base M5 (MacBook Air, 16 GB) only, where the processor holds the frame back: frames over 100 ms
  # 86 -> 2 in 4 minutes standing in the city, one run each. Other families were not measured and keep it off.
  if [ "${WINMAC_SET:-}" = 16gb ] && [ "$fg_family" = 1010 ]; then d WINMAC_METAL_THREAD_PRIORITY submit,completion; fi
  # Indirect dispatches from the title's own arguments, but for the first behind a WINMAC_DRAIN_BEFORE commit (the meshlet
  # cull), which keeps the clamp (5): on for Apple family 10 (M5, M6), where far trees and buildings stayed steady in play
  # on an M5 Pro. 1 runs that one directly too and made them blink there. The other families take the clamp (0); on family 8 repro-native.sh may have set 4 before this.
  if [ "$fg_family" = 1010 ]; then d WINMAC_METAL_DIRECT_INDIRECT_COMPUTE 5; else d WINMAC_METAL_DIRECT_INDIRECT_COMPUTE 0; fi
  # Processor work of the title and of WinMac's own threads done in a shorter way, with the same results: pauses without
  # a Wine timer, two yields in the middle of a frame left out, the search for hidden objects, bone matrices, the path
  # search's table and the sound mixer's filters. Those that replace the title's code act on the supported build only.
  # On for every Apple family, as nothing in them depends on the GPU; run on family 10 (M5 Pro) only. 0 turns each off.
  d WINMAC_SLEEP_PLAIN 1;       d WINMAC_TASK_YIELDS 1
  d WINMAC_HIDDEN_CHECK 1;      d WINMAC_BONE_MATRICES 1
  d WINMAC_PATH_TABLE 1;        d WINMAC_MIXER_FILTER 1
  d WINMAC_DETAIL_WITH_INPUT 1
  # Copies between depth textures and their twins run as one group, a scratch buffer is not cleared before it is written
  # whole, the title's own copies of shadow maps run as texture copies, and the estimated light uses cheaper maths and
  # wider groups. Apple family 10 only: not tried on 7 to 9 here,
  # where a default for the Metal 4 queue taken from family 10 has hung the GPU before (#663). 0 turns each off.
  # The cheaper maths is on for family 7 (M1) as well, where its author tried it; it changes no order of the GPU's work.
  if [ "$fg_family" = 1007 ]; then d WINMAC_METAL_AMBIENT_FAST_TRIG 1; fi
  if [ "$fg_family" = 1010 ]; then
    d WINMAC_METAL_TWIN_JOIN 1;           d WINMAC_METAL_BLIT_SCRATCH 1
    d WINMAC_METAL_AMBIENT_FAST_TRIG 1;   d WINMAC_METAL_AMBIENT_CACHED_GROUPS 1
    d WINMAC_METAL_DEPTH_COPY 1
  fi
  # The picture's depth without the GPU's compression: no black squares that blink around leaves and edges on Apple
  # family 9 (M3, M4). Tried on an M3 Max only. 0 turns it off.
  if [ "$fg_family" = 1009 ]; then d WINMAC_METAL_PLAIN_DEPTH 1; fi
  # Apple family 9 (M3, M4) goes back to what v0.1.15 had for three switches measured on family 10 only. With v0.1.16's
  # values the Metal 4 queue reported GPU hangs there (iogpu=3) and whole Macs froze (#663: M3 Pro, M4 Pro; #241: M4 Max).
  # On the M4 Max the same save gave 29 GPU errors in 2.8 minutes with alias visibility on and none in 3.2 with it off,
  # both with the locks and 256 MiB heaps; with all three as in v0.1.16 the title ended after 12 s. One run each, and the
  # cause is not known: an M3 Max had no error in four runs with alias visibility alone added to v0.1.15 (#562). Without
  # it far scenery can blink, as in v0.1.15 (WINMAC_WAIT_FOR_CULL=1). Each value set by hand still wins.
  if [ "$fg_family" = 1009 ]; then d WINMAC_MTL4_ALIAS_VISIBILITY 0; fi
  if [ "${WINMAC_SET:-}" = 16gb ]; then d WINMAC_METAL_BUF_HEAP_MB 64
  elif [ "$fg_family" = 1009 ]; then d WINMAC_METAL_BUF_HEAP_MB 256
  else d WINMAC_METAL_BUF_HEAP_MB 32; fi
  # The translator's shorter 16-bit float roundings, the same bits as its default ones. Measured on Apple family 10
  # only, no GPU error. On for every family
  # because the results are the same; families 7 to 9 (M1 to M4) are not measured for speed (#374). The first launch
  # with it translates every shader again. 0 turns it off.
  d WINMAC_F16_LEAN 1
  # 16-bit float sums, products and multiply-adds on the GPU's own binary16 arithmetic. Exact where that rounds once to
  # nearest even and keeps denormals. It is for the title's matrix-multiply and compute-graph programs. Measured on
  # Apple family 10 only: no GPU error, the picture as before. On by default on every family since 20 Dec 2026
  # (families 7 to 9 not measured). The first launch with it translates every shader again. 0 turns it off.
  d WINMAC_NATIVE_F16 1
  # The performance switches of the m4max-seriesx set (#381), on by default on every Apple family since 20 Dec 2026.
  # Measured on Apple family 10 (Rosetta and native ARM64 Wine, 0 GPU errors) and by its author on family 9 (M4 Max 36 GB).
  # Families 7 and 8 (M1, M2) are not measured. Each one below takes its off value to turn it off (README, "Known
  # issues and fixes"). The first launch with them translates every shader again and prepares the Metal 4 pipelines.
  # Shader translation: fast float maths (relaxes results around zeros, denormals and rounding), the D3D9 legacy
  # multiply without its 0 * anything guard, direct min/max, native 16-bit float host ops, wave64 group skips, full
  # DXIL clean-up.
  d WINMAC_F16_HOST 1
  d WINMAC_METAL_F16_RNE 0
  d WINMAC_FAST_MATH 1
  d WINMAC_FAST_FLUSH 1
  d WINMAC_FAST_MINMAX 1
  d WINMAC_FAST_LEGACY_MUL 1
  d WINMAC_DXIL_FAST_MATH 1
  d WINMAC_HALVES_FAST_FIRST 1
  d WINMAC_HALVES_GROUP_SKIP 1
  # Lamps don't lose their light in black squares. Applies to: Apple family 9 (M3, M4), played on an M3 Max only; 0 turns it off.
  if [ "$fg_family" = 1009 ]; then d WINMAC_CONSERVATIVE_GRID 1; fi
  # The same without a geometry program: what sorts lamps into cells is drawn again at the corners of a cell, on 16 layers so
  # that all cores of the GPU take part. Every Apple family; on family 9 it takes only the draws the switch above leaves
  # out. No shader is translated again. Not yet played on any family. 0 turns each off.
  d WINMAC_GRID_CORNERS 1;        d WINMAC_GRID_CORNER_LAYERS 16
  d WINMAC_SHADER_CLEAN 1
  # On Apple family 7 (M1 and M1 Max) add only the two measured passes, 64 and 128.
  # Families 9 and 10 keep following the shader defaults.
  case "$fg_family" in
    1007) d WINMAC_SHADER_CLEAN_PASSES 223 ;;
    1009|1010) ;;
    *) d WINMAC_SHADER_CLEAN_PASSES 31 ;;
  esac
  # Lighter shaders (docs/tuning.md). Applies to: Apple family 9 (M3, M4), measured on an M3 Max only. 0 turns each off.
  if [ "$fg_family" = 1009 ]; then
    d WINMAC_OWN_LIGHTS 2;  d WINMAC_SHADER_BITS 1; d WINMAC_CUBE_DIRECT 1
    d WINMAC_TYPED_ONE 1;   d WINMAC_SLOT_NULLS 1
  fi
  # With hardware rays the top-level structures are updated where they stand, 12 times in a row at most, in place of
  # being built each frame. Measured on Apple family 10 (M5 Pro) only.
  if [ "$fg_family" = 1010 ] && [ "${WINMAC_METAL_RT:-}" = only ]; then d WINMAC_METAL_RT_TOP_REFIT 12; fi
  # Hardware rays build their structures on a Metal 4 queue of their own, beside passes that need none (ray-queue.h). On for
  # every Apple family; run on family 10 (M5 Pro) only. 0 turns it off.
  # Against GPU stops in ray work, seen on Apple family 9 (M3, M4) only: a command buffer that traces rays, and the two after
  # it, go to the GPU when the one before is done, and rays never begin an encoder. Not run on that family here, and not
  # proven to help. 0 turns each off.
  case "${WINMAC_METAL_RT:-}" in only|1)
    d WINMAC_MTL4_RT_QUEUE 1
    if [ "$fg_family" = 1009 ]; then
      d WINMAC_MTL4_TURNS 2; d WINMAC_MTL4_RAY_START 6; d WINMAC_MTL4_RAY_START_AFTER_ERROR 8
    fi ;;
  esac
  d WINMAC_METAL_REFLECTION_OPT 1
  d WINMAC_SHADOW_26 1
  # Metal 4: command queue with inline MetalFX, exact-box blit coalescing, Metal 4 pipeline compiler (families 7 and 8
  # kept Metal 3 before; unmeasured there), forward-progress and contention hints (macOS 27).
  # FSR 4 runs on the Metal 4 command queue too: it is encoded in line on the queue's own command buffer. The
  # hand-off to a Metal 3 command buffer it took before stalled for about 4 s, about every 10 minutes on Apple family
  # 10 (24 GB M5 Pro) and every few seconds on a 16 GB Mac (#452). In line: 40,499 frames on the M5 Pro without one;
  # not yet confirmed on a 16 GB Mac. WINMAC_METAL4_CMD=0 takes the Metal 3 queue.
  d WINMAC_METAL4_CMD 1
  d WINMAC_MTL4_BLIT_COALESCE 2
  d WINMAC_MTL4_FX 1
  # On macOS 26 the Metal 4 pipeline compiler ended the game at the start with a divide by zero inside Metal (#484, M4,
  # Apple family 9: starts with 0), so the Metal 3 compiler is kept there. sw_vers can name macOS 26 "16".
  macos_major=$(sw_vers -productVersion 2>/dev/null || true); macos_major=${macos_major%%.*}
  case "$macos_major" in
    # WINMAC_METAL_MTL4_MACOS26=1 or 2 steps over that divide, so the Metal 4 compiler is on with it.
    16|26) case "${WINMAC_METAL_MTL4_MACOS26:-0}" in 1|2) d WINMAC_METAL_MTL4_COMPILER 1 ;; *) d WINMAC_METAL_MTL4_COMPILER 0 ;; esac ;;
    *) d WINMAC_METAL_MTL4_COMPILER 1 ;;
  esac
  d WINMAC_METAL_FWD_PROGRESS 2
  d WINMAC_METAL_CONTENTION_RELIEF 1
  # Converter: no bounds checks (already off on family 10) and no inserted loop yields. On families 7 and 8 a stray
  # out-of-range read could now fault the GPU: WINMAC_METAL_BOUNDS=1 puts the checks back.
  d WINMAC_METAL_BOUNDS 0
  d WINMAC_METAL_IR_YIELD 0
  # Barriers: targeted compute barriers in place of serial compute, enhanced-barrier no-op filter and stage/access
  # scoping, one clamp pass.
  # 0 needs the barrier of the second switch: with that list emptied by hand, `direct` stays.
  if [ -n "${WINMAC_METAL_BARRIER_AFTER_PIPES-unset}" ]; then
    d WINMAC_METAL_SERIAL_COMPUTE 0
  else
    d WINMAC_METAL_SERIAL_COMPUTE direct
  fi
  d WINMAC_METAL_BARRIER_AFTER_PIPES d511f57ab09c0a90
  d WINMAC_METAL_BARRIER_FILTER 1
  d WINMAC_METAL_SCOPED_BARRIERS 1
  d WINMAC_METAL_SINGLE_CLAMP 1
  # CPU, bridge and streaming: texture heap cache, scratch and packet reuse, heap assist, DirectStorage memory cache
  # (sized by the Mac's memory: 1 GiB from 24 GB, 512 MiB at 16 GB, 256 MiB below; 128 MiB beside the store on disk,
  # WINMAC_DSTORAGE_STORE=bcpack, which answers what memory let go), batched DirectStorage, the
  # handle-table guard, XInput polled off the title's thread.
  d WINMAC_METAL_TEX_HEAP_CACHE 1
  d WINMAC_METAL_SYNC_SCRATCH 1
  d WINMAC_PACKET_REUSE 1
  d WINMAC_METAL_HEAP_ASSIST 1
  d WINMAC_DSTORAGE_MEMCACHE 1
  mem_all=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  if [ "${WINMAC_DSTORAGE_STORE:-}" = bcpack ]; then d WINMAC_DSTORAGE_MEMCACHE_MB 128
  elif [ "$mem_all" -ge 25769803776 ]; then d WINMAC_DSTORAGE_MEMCACHE_MB 1024
  elif [ "$mem_all" -ge 17179869184 ]; then d WINMAC_DSTORAGE_MEMCACHE_MB 512
  else d WINMAC_DSTORAGE_MEMCACHE_MB 256; fi
  d WINMAC_DSTORAGE_BATCH 1
  d WINMAC_HANDLE_FIX 1
  d WINMAC_XINPUT_ASYNC 1
  d WINMAC_METALFX_FG_PROJECT 1
  d WINMAC_METALFX_FG_EDGE 1
  # Generated frames made by one step that checks each motion against both rendered frames, in place of MetalFX and the
  # guards: far less tearing under the car, at poles and overhead wires, for less GPU time than MetalFX.
  # Measured on Apple family 7 (M1 Max) and family 10 (M5 Pro), played on an M3 Max for family 9 (it needs FG_PROJECT).
  # Lane lines close behind the car can still break in daylight. 0 turns it off; swap changes over every 8 s, with a
  # green dot while it is on.
  d WINMAC_METALFX_FG_SETTLE 1
  # With HDR10 output that step takes the scene as it is before the HUD goes over it. Without this every generated frame
  # moves the HUD with the scene, and the HUD flickers. Apple families 9 and 10, played on an M5 Pro and an M3 Max only; 0 turns it off.
  [ "${WINMAC_HDR:-0}" = 0 ] || d WINMAC_METALFX_FG_SCENE 1
  # A block of title memory is guarded and opened under the lock of its 4 MiB stripe instead of one guard lock held across
  # calls into Wine, on which threads waited. It changes every path that protects
  # title memory: a stale texture, a freeze or a crash in a write would be this, 0 to rule out.
  d WINMAC_WATCH_STRIPES 1
  # The window is drawn at the display's own pixels (two a point on a Retina display) instead of macOS doubling a
  # drawable of one pixel a point. Black screens with it were reported on one Mac: 0 turns it off.
  d WINMAC_METAL_RETINA 1
  # How the finished picture is scaled to those pixels. Nearest doubles some columns and rows and not others at 1.58 or 1.75
  # times, so every edge and the HUD's text come out uneven. MetalFX spatial where it was measured (Apple family 10; frame
  # generation scales twice as many pictures); linear elsewhere, one read a pixel as nearest has. A picture as large as its place on the
  # screen is drawn as it is. nearest gives the old picture.
  # Not on an M6, which reports family 10 as well: with FSR 4 on the Metal 4 queue it stood still for 4 s again and again
  # (19 times in 8.5 minutes over three runs), and never in 21 minutes with nearest or linear (#517, one 16 GB M6).
  case "$fg_family $(sysctl -n machdep.cpu.brand_string 2> /dev/null)" in
    "1010 Apple M6"*) d WINMAC_METAL_PRESENT_FILTER linear ;;
    1010\ *) d WINMAC_METAL_PRESENT_FILTER metalfx ;;
    *) d WINMAC_METAL_PRESENT_FILTER linear ;;
  esac
  # Left off: WINMAC_WATCH_TAKE_MANY, WINMAC_WATCH_BATCHES, WINMAC_METAL_UNMAP_BATCH and WINMAC_METAL_PUMP_WRAP_CACHE
  # (they brought nothing, and more write faults) and WINMAC_WATCH_READ_AHEAD (it opened no block ahead).
  # A copy that names a mip level WINMAC_METAL_TEX_MIP_DROP left out goes on with the texture made again whole, where the
  # copy itself was dropped before (skin in coloured noise). 0 turns it off.
  d WINMAC_METAL_MIP_COPY_WHOLE 1
  # The title's mip streaming replaced: a streamed texture's levels live on the GPU only, at the levels streamed in,
  # which takes less memory. 0 turns it off.
  d WINMAC_MIPS_ON_CARD 1
  # The alias pool's render targets share GPU memory where the title has them share pages, which takes less memory at the
  # device's peak and at a reset. Skin in coloured noise was seen in some runs with it and not
  # explained: 0 turns it off.
  d WINMAC_METAL_ALIAS_SHARE 1
  # The title's stream pool (3,977 MiB wired whole as a Series S) is never made; its pager hands out an arena that
  # becomes memory in 32 MiB steps and gives empty steps back. It needs
  # WINMAC_MIPS_ON_CARD=1 and residency asked for again every 250 ms (WINMAC_METAL_RESIDENCY_KEEP; without it macOS
  # dropped 3 GiB of the residency set for seconds, the picture black meanwhile). WINMAC_PAGER_ARENA=0 turns it off.
  d WINMAC_PAGER_ARENA 1
  d WINMAC_METAL_RESIDENCY_KEEP 250
  # Texture and sampler view entries kept by view index, so a slot given a view made before skips the view table, the
  # texture lookup and the sampler map. 0 turns it off.
  d WINMAC_METAL_VIEW_CACHE 1
  # Placed texture views kept by record, their shards swept again only after they grow, and texture pages last seen all
  # zero compared with zeros before they are hashed. The picture is the same. 0 turns each off.
  d WINMAC_METAL_PLACED_CACHE 1
  d WINMAC_METAL_AMORTIZE_VIEW_PRUNE 1
  d WINMAC_METAL_CLEAN_VERIFY 1
  # Left off: WINMAC_METAL_VIEWED_SCAN and WINMAC_METAL_LATE_ENTRIES (with the view cache together, coloured blocks over
  # skin in one run); WINMAC_APU_ASYNC, WINMAC_DSP_ASYNC and WINMAC_DSP_RAMP (with WINMAC_AUDIO_PRIORITY
  # and WINMAC_PROCESS_PRIORITY, which are on above, slower).
  # Left off: WINMAC_BCPACK_FAST (under Rosetta faster for 256 KiB of output or more, slower
  # for smaller BC7 and BC6H textures).
fi
# Slow state (docs/SLOW-RUNS.md "Optional: the wire limit"): raising the limit needs root, so only a hint,
# and only on Macs with 48 GB or more (the only size measured).
[ "$(sysctl -n hw.memsize 2>/dev/null || echo 0)" -lt 51539607552 ] ||
  [ "$(sysctl -n vm.global_user_wire_limit 2>/dev/null || echo 0)" -ge 68719476736 ] ||
  echo "play-main-mac.sh: runs may slow down partway; see docs/SLOW-RUNS.md \"Optional: the wire limit\" (needs sudo)" >&2
exec "$(dirname "$0")/winmac.sh" run --execute "$exe" "$@"
