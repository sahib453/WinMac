# Native mod UI, ABI v1

A trusted Windows x64 plugin may export
`BOOL WINAPI WinMacModUiV1(const Input*, Frame*)` after its V2/V1 initializer.
One provider is supported, on Metal only; registration failures stop startup.
Existing plugins without this export are unchanged. Enable plugin loading with
`WINMAC_MODS=1` or `WINMAC_MODS_DIR`; merely building this support does not load any plugins.

The exact value/pointer layout is defined in
[`crates/winmac-gpu/src/mod_ui.rs`](../crates/winmac-gpu/src/mod_ui.rs) and matched by
[`tools/metal/bridge/mod-ui.m`](../tools/metal/bridge/mod-ui.m).
Sizes on x64: Input 456, Vertex 20, Command 32, Texture 24, Frame 216 bytes.
Input keys start at byte 72, text at 328; frame pointers at 24 and error text at 56.
All counts/IDs are uint32; indices are uint32. Vertex color is RGBA8 packed least-significant
red. Coordinates and clip rectangles are top-left-origin drawable pixels.

Input flags: focused 1, suspended by host settings 2, drawable ready 4,
selective input capture supported 8.
Input contains 256 Windows virtual-key states (generic and side-specific modifiers),
up to 32 Unicode scalars, five mouse buttons, absolute mouse position and wheel deltas,
XInput-format pad buttons, normalized sticks/triggers, and elapsed seconds.
The AppKit monitor reads the actual Metal window, separately from captured gameplay mouse-look.
No unfocused/global keyboard monitor is installed.

Frame flags: open 1, capture this poll 2, wants text 4, unchanged geometry 8.
An unchanged frame must contain no new buffers. It can hide and redisplay retained
geometry by changing the open flag. A normal empty closed frame instead clears geometry.
Return zero on failure and write a bounded
error string; the host logs/displays the error, hides the renderer and stops callbacks.
If this happens after gameplay toggles were enabled, restart the game to unload the trainer;
disabling the UI is not a promise that the plugin's script-thread effects have been undone.

Textures are complete RGBA8 uploads (create/replace) or deletes keyed by nonzero ID.
No plugin GPU handles cross this boundary. Commands specify triangle index count, index offset,
base vertex, texture ID and clip rectangle. Custom draw callbacks are not supported.
Bounds: 1,000,000 vertices, 3,000,000 indices and drawn indices, 16,384 commands,
64 texture changes, 16 live textures, 4096x4096 per texture and 64 MiB uploaded per callback.
The host rejects malformed ranges, IDs, lifecycle and nonfinite geometry before submission.

Calls are serialized under the provider lock on GameInput polling threads, before input filtering.
Buffers remain plugin-owned and readable until its next **UI** callback; the capture
callback must not invalidate them. The host validates and the Metal bridge copies them
synchronously before permitting that next UI callback. Do not retain input/frame
pointers, unwind through the callback, or reenter GameInput. This is a trusted native-code interface,
not a sandbox: readable pointer lifetimes are the plugin's responsibility.

Queue all gameplay work to the title's script thread. F10/View+Menu settings take priority via the
suspended flag. Capture opening and closing polls too; the existing release barrier prevents
held controls reaching the game afterward. Cursor capture follows the open flag, not text focus.
The renderer draws after the game and host overlays on both real and interpolated frames.
Both the Metal 3 and Metal 4 presentation paths draw the UI. If a plugin accepts
input but its menu is invisible while host settings still appear, rebuild the
matched bridge with this support; the initial extension omitted the Metal 4
draw calls. No key rebinding or shader-cache reset is needed.
It follows the host's SDR/HDR output format and converts UI colors with the host's HDR paper white
and PQ layer-white scaling.
New buffers/textures are immutable after submission; retained Metal command buffers preserve
old resources until outstanding frames complete. Metal 4 uses an immutable residency
set for each UI submission and retains its resources until presentation feedback.

## Optional selective input capture

A provider may also export `BOOL WINAPI WinMacModCaptureV1(const Input*, Capture*)`.
It is called after the UI callback, under the same lock. `Capture` is 280 bytes:
six uint32 fields (`size`, `flags`, `pad_buttons`, `pad_axes`, `mouse_buttons`,
`mouse_motion`) followed by 256 byte-valued virtual-key ownership flags.
All fields default to zero except `size`, which must be 280. Unknown bits are rejected.

- `flags` bit 0 releases the gameplay mouse cursor for the plugin.
- `pad_buttons` uses XInput bits. `pad_axes` bits 0/1 own the left/right stick;
  bits 2/3 own the left/right trigger.
- `mouse_buttons` owns any of the five mouse buttons. `mouse_motion` is 0 or 1.
- A key byte is 0 (pass through) or 1 (consume).

Ownership is independent of visible HUDs. With this export the open frame flag does not
release the cursor or consume gameplay input by itself. The frame's capture flag still
requests blanket capture; omit it when using a selective mask. Captured held keys and
pad controls remain blocked until released; other controls keep reaching the game.
Mouse-button releases are tracked separately, and replacement controllers do not inherit
the previous controller's held-control barrier. Host settings retain priority.
Plugins without the export keep their original blanket-capture behavior.
Selective capture filters gameplay input, not host shortcuts: F7 and F11 retain
their existing behavior, and F10/View+Menu settings are handled first.

On the v0.1.20 base this extension raises the internal PE/Unix Metal bridge ABI from 43 to 44.
The UI entry is 33, after upstream's HDR display entry 30, writable-memory entry 31 and batch-release entry 32.
The plugin-facing UI and capture APIs are unchanged; existing plugins need no rebuild.
Install both halves and the host together. The mod extension itself does not change shader translation,
cache keys or game pipeline archives; an upstream WinMac update can still require new cache entries.
The optional FSR4 and speaker bridge builds include this same source and need the matched ABI too.

Applies to native Metal on all Apple families; measured on Apple family 10 (M5 Pro) only.
Other GPU families and native ARM64 Wine have not been runtime-validated for this extension.
This is a single-provider API, not a general UI toolkit or a multi-plugin compositor.

Validation: focused `mod_ui` Rust tests, existing GameInput and loader regressions, and
`sh tools/macos/tests/mod-ui.sh [optional-exported-trainer-frame]` for actual Metal pixel checks,
including offscreen HDR format and paper-white conversion even without an EDR display.
On macOS 26 with a matching SDK, the pixel tests also compile both Metal 4
presentation call sites and compare their output with Metal 3, including an optional
exported plugin frame. This rendering fix applies to all Apple families; measured
on Apple family 10 (M5 Pro) only, not a full gameplay validation on other chips.
Set `WINMAC_TEST_BRIDGE` to a built x86_64 `winmac_metal.so` to also check initialization
and the distinct HDR, writable-memory, batch-release and UI calls through its real dispatch table.

```sh
cargo test --locked -p winmac-hle --lib mod_ui
cargo test --locked -p winmac-hle --lib gameinput::tests
cargo test --locked -p winmac --bin winmac mods::tests
tools/macos/test-wine.sh --locked -p winmac-gpu -p winmac-hle --lib mod_ui
tools/macos/test-wine.sh --locked -p winmac-hle --lib gameinput::tests
tools/macos/test-wine.sh --locked -p winmac --bin winmac mods::tests
WINMAC_TEST_BRIDGE="$PWD/target/metal/x86_64-unix/winmac_metal.so" \
  sh tools/macos/tests/mod-ui.sh
```

At the current upstream base, the GPU crate's non-Windows unit-test target does
not compile: a descriptor test helper references the Windows-only `metal`
module. Run the GPU ABI tests through the Windows/Wine command above; the HLE
and loader tests can also run directly on macOS.
