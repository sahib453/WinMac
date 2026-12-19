// The unix side of WinMac's Metal backend. Wine calls these entries from
// winmac.exe through ntdll's __wine_unix_call with one argument pointer, on
// the calling thread's unix stack (1 MiB). Every argument struct holds only
// 64-bit words and byte arrays, so Win64 and SysV lay it out alike; the Rust
// side (crates/winmac-gpu/src/metal/bridge.rs) declares the same structs.
//
// Objects are handed to the PE side as handles: a retained pointer as a
// 64-bit word, released by the release entry. Both halves share one address
// space, so the PE side's memory (command streams, argument bytes, uploads)
// is read here in place.
//
// The source is in bridge/, one file for each thing the bridge does. They are
// one compiled unit: they share file-scope state, so each is included here,
// after the parts it builds on. A new part goes in this list.

// The headers, the shared state and what every part uses.
#include "bridge/prelude.m"
#include "bridge/globals.m"
#include "bridge/timeline.m"
#include "bridge/support.m"

// Memory kept resident, and the set-up.
#include "bridge/frame-spacing.m"
#include "bridge/residency.m"
#include "bridge/init.m"

// The window and its input.
#include "bridge/window.m"
#include "bridge/mouse.m"
#include "bridge/title-view.m"

// Presenting a frame.
#include "bridge/present-pipeline.m"
#include "bridge/frame-generation.m"
#include "bridge/panels.m"
#include "bridge/frame-levels.m"
#include "bridge/picture-viewport.m"
#include "bridge/capture.m"
#include "bridge/discord-presence.m"
#include "bridge/present.m"

// Resources handed in, shaders and pipelines.
#include "bridge/handles.m"
#include "bridge/shader-converter.m"
#include "bridge/compute-pipeline.m"
#include "bridge/graphics-pipeline.m"

// The command stream and the passes the bridge adds to it.
#include "bridge/command-stream.m"
#include "bridge/indirect-clamp.m"
#include "bridge/depth-sync.m"
#include "bridge/clear-passes.m"
#include "bridge/metalfx-upscale.m"
#include "bridge/ambient.m"
#include "bridge/gpu-errors.m"
#include "bridge/ray-tracing.m"
#include "bridge/gpu-timing.m"
#include "bridge/submit.m"

// Resources made here.
#include "bridge/heaps.m"
#include "bridge/textures.m"
#include "bridge/buffers.m"
#include "bridge/pipeline-archive.m"
#include "bridge/thread-qos.m"

// The table of entries, last: it names every entry above.
#include "bridge/entries.m"
