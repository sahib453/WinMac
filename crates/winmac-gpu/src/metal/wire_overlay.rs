//! mac: `WINMAC_WIRE_OVERLAY=1` (set by the launcher on Apple family 10; `0` turns it off): overhead wires drawn again at output resolution after the
//! temporal upscale.
//!
//! The title draws power lines and similar thin geometry with conservative rasterization, which lights
//! every pixel a triangle touches. Apple GPUs have none, so at render resolution a wire thinner than a
//! pixel loses most of its pixels, and the upscaler (MetalFX or FSR 4) is left with a thin, broken line.
//!
//! Such draws (opaque scene geometry with conservative rasterization: [`scene_wire`]) stay in the
//! G-buffer as they are, and are kept until their render pass ends ([`Capture`]): the title's vertex or mesh
//! program and its arguments, with the bridge's coverage fragment program in place of the title's. Right after
//! that pass, in the same list, they are drawn again ([`cover`]) into two targets of the upscaler's output
//! size: coverage (`R16Float`, added up over a grid of sub-pixel offsets) and the nearest wire's depth
//! (`R32Float`). Not later: a kept draw names title memory and descriptors, which the title may fill with
//! something else once its own pass is done (drawn after the upscale, wires near the player's house came out
//! as large dark shapes in wrong places).
//!
//! Right after the upscale, in submission order (`metal::queue`), a compute pass (`K_WIRE_RESOLVE`,
//! tools/metal/bridge/wire-overlay.h) takes the upscaler's jitter out of the coverage, drops what is behind
//! the scene depth and darkens the upscaled colour toward the wire colour by the rest, in a tone-mapped
//! space, so a sub-pixel wire against bright sky stays a smooth, anti-aliased line once the title tone-maps.
//!
//! The output's size and depth direction are the last upscale's: the first frame has no overlay.
//!
//! Adapted from earlier GPL-3.0-or-later projects (see NOTICE).
//!
//! Switches (read once):
//! - `WINMAC_WIRE_OVERLAY=1`: on (the launcher sets it on Apple family 10; unset or `0`: off).
//! - `WINMAC_WIRE_OVERLAY_COLOR=r,g,b` (or one value): linear colour wires darken toward (0.05).
//! - `WINMAC_WIRE_OVERLAY_SAMPLES=1|4|9`: draws per wire at sub-pixel offsets (9, a 3x3 grid).
//! - `WINMAC_WIRE_OVERLAY_GAIN`: coverage multiplier (0.85).
//! - `WINMAC_WIRE_OVERLAY_BIAS`: relative depth tolerance (0.01).
//! - `WINMAC_WIRE_OVERLAY_FADE=<metres>`: fades wires out toward this distance (140; 0: none; reversed
//!   depth only).
//! - `WINMAC_WIRE_OVERLAY_OPACITY`: how strongly the title's own opacity of a wire counts (4: a wire it
//!   draws in a quarter of its pixels or more is drawn in full, one it fades out is not drawn; 0: not at all).
//! - `WINMAC_WIRE_OVERLAY_JITTER=1|-1|0`: takes the upscaler's jitter out of the coverage (1), adds it
//!   (-1) or leaves it (0).

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use super::stream::{Attachment, RenderStage, Stream};
use super::{Handle, Metal, Object, TextureArgs};
use crate::pipeline::metal::MetalPipeline;

struct Config {
    on: bool,
    color: [f32; 3],
    gain: f32,
    bias: f32,
    fade: f32,
    jitter: f32,
    opacity: f32,
    samples: Vec<(f32, f32)>,
}

fn env_f32(name: &str) -> Option<f32> {
    std::env::var(name).ok().and_then(|v| v.trim().parse::<f32>().ok()).filter(|f| f.is_finite())
}

fn config() -> &'static Config {
    static C: OnceLock<Config> = OnceLock::new();
    C.get_or_init(|| {
        let color = std::env::var("WINMAC_WIRE_OVERLAY_COLOR")
            .ok()
            .and_then(|v| {
                let parts: Vec<f32> = v.split(',').filter_map(|p| p.trim().parse::<f32>().ok()).collect();
                match parts.as_slice() {
                    [g] => Some([*g; 3]),
                    [r, g, b] => Some([*r, *g, *b]),
                    _ => None,
                }
            })
            .map_or([0.05; 3], |c| c.map(|x| x.max(0.0)));
        let n = std::env::var("WINMAC_WIRE_OVERLAY_SAMPLES").ok().and_then(|v| v.trim().parse::<u32>().ok()).unwrap_or(9);
        let c = Config {
            on: crate::switch::on("WINMAC_WIRE_OVERLAY"),
            color,
            gain: env_f32("WINMAC_WIRE_OVERLAY_GAIN").map_or(0.85, |g| g.max(0.0)),
            bias: env_f32("WINMAC_WIRE_OVERLAY_BIAS").map_or(0.01, |b| b.clamp(0.0, 1.0)),
            fade: env_f32("WINMAC_WIRE_OVERLAY_FADE").map_or(140.0, |f| f.max(0.0)),
            jitter: env_f32("WINMAC_WIRE_OVERLAY_JITTER").map_or(1.0, |j| j.clamp(-1.0, 1.0)),
            opacity: env_f32("WINMAC_WIRE_OVERLAY_OPACITY").map_or(4.0, |o| o.max(0.0)),
            samples: sample_offsets(n),
        };
        if c.on {
            tracing::info!(
                color = ?c.color,
                samples = c.samples.len() as u64,
                gain = c.gain,
                bias = c.bias,
                fade = c.fade,
                jitter = c.jitter,
                opacity = c.opacity,
                "WINMAC_WIRE_OVERLAY: wires drawn again at output resolution after the upscale"
            );
        }
        c
    })
}

/// Sub-pixel offsets (output pixels) of the `n` draws per wire: 1, a 2x2 grid or a 3x3 grid, centred on
/// the pixel.
fn sample_offsets(n: u32) -> Vec<(f32, f32)> {
    let grid = match n {
        0 | 1 => 1,
        2..=4 => 2,
        _ => 3,
    };
    let step = 1.0 / grid as f32;
    let first = -0.5 + step / 2.0;
    (0..grid * grid).map(|i| (first + (i % grid) as f32 * step, first + (i / grid) as f32 * step)).collect()
}

/// Whether `WINMAC_WIRE_OVERLAY` is on for this run.
pub(crate) fn on() -> bool {
    config().on
}

/// A wire draw kept from the open render pass.
pub(crate) struct Capture {
    pub(crate) pipeline: &'static MetalPipeline,
    pub(crate) viewports: Vec<[f32; 6]>,
    /// The title's non-fragment arguments and the draw.
    pub(crate) stream: Stream,
}

/// The most draws kept in one render pass.
pub(crate) const MOST: usize = 8192;

/// The last upscale's target ([`cover`] draws for its output size and depth direction).
static LAST: Mutex<Option<Target>> = Mutex::new(None);
/// The size of the targets that hold this frame's coverage; `None` until its first wire pass is submitted
/// (which clears them first) and after the upscale or present that ends it.
static DRAWN: Mutex<Option<[u32; 2]>> = Mutex::new(None);

/// Passes drawn, draws in them, and draws left out (no overlay pipeline, or not the main view's).
static PASSES: AtomicU64 = AtomicU64::new(0);
static DRAWS: AtomicU64 = AtomicU64::new(0);
static DROPPED: AtomicU64 = AtomicU64::new(0);

fn lock<T>(m: &'static Mutex<T>) -> std::sync::MutexGuard<'static, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// At a present: coverage no upscale used this frame goes, so it is not in the next frame's.
pub(crate) fn presented() {
    *lock(&DRAWN) = None;
}

/// What the overlay draws over: the upscaler's output and the scene depth.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Target {
    pub(crate) dst: Handle,
    pub(crate) depth_resource_id: u64,
    pub(crate) input: [u32; 2],
    pub(crate) output: [u32; 2],
    /// The upscaler's jitter (input pixels).
    pub(crate) jitter: [f32; 2],
    pub(crate) reversed: bool,
    pub(crate) near: f32,
}

/// The coverage and wire depth targets for an output size.
fn targets(m: &Metal, size: [u32; 2]) -> Option<(Object, Object)> {
    static TEX: Mutex<Option<([u32; 2], Object, Object)>> = Mutex::new(None);
    let mut t = lock(&TEX);
    if let Some((s, c, z)) = *t
        && s == size
    {
        return Some((c, z));
    }
    let make = |format| {
        m.texture(TextureArgs {
            kind: 2, // MTLTextureType2D
            format,
            width: u64::from(size[0]),
            height: u64::from(size[1]),
            depth: 1,
            layers: 1,
            levels: 1,
            samples: 1,
            usage: 1 | 4, // shader read, render target
            storage: 2,   // private
            ..Default::default()
        })
    };
    let (c, z) = (make(super::format::mtl::R16_FLOAT)?, make(super::format::mtl::R32_FLOAT)?);
    // Older ones may still be in use by a command buffer in flight: they stay (sizes rarely change).
    *t = Some((size, c, z));
    Some((c, z))
}

fn put_f32(b: &mut [u8], at: usize, v: f32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}

/// How a wire draw's viewport (render size) maps to the output: the scale in x and y, `None` when it is not
/// the main view's (it starts at the corner and has the output's shape).
fn scale(v: &[f32; 6], output: [u32; 2]) -> Option<(f32, f32)> {
    let (w, h) = (v[2].abs(), v[3].abs());
    let (ow, oh) = (output[0] as f32, output[1] as f32);
    let corner = v[0] == 0.0 && (v[1] == 0.0 || v[3] < 0.0);
    (corner && w >= 1.0 && h >= 1.0 && (w * oh - h * ow).abs() <= 0.02 * w * oh).then(|| (ow / w, oh / h))
}

/// Draws the wires of the render pass that just ended into the coverage targets, on the same stream; their
/// size, `None` when nothing is drawn.
pub(crate) fn cover(s: &mut Stream, caps: &[Capture]) -> Option<[u32; 2]> {
    let last = (*lock(&LAST))?;
    let m = super::metal()?;
    let items: Vec<(Handle, (f32, f32), &Capture)> = caps
        .iter()
        .filter_map(|c| Some((c.pipeline.wire_overlay()?, scale(c.viewports.first()?, last.output)?, c)))
        .collect();
    DROPPED.fetch_add((caps.len() - items.len()) as u64, Ordering::Relaxed);
    if items.is_empty() {
        return None;
    }
    let (cov, depth) = targets(m, last.output)?;
    let cfg = config();
    let [ow, oh] = last.output;
    // struct WireArgs (wire-overlay.h): near, fade, weight, opacity, flags.
    let mut frag = [0u8; 32];
    put_f32(&mut frag, 0, last.near);
    put_f32(&mut frag, 4, if last.reversed && last.near > 0.0 { cfg.fade } else { 0.0 });
    put_f32(&mut frag, 8, 1.0 / cfg.samples.len() as f32);
    put_f32(&mut frag, 12, cfg.opacity);
    frag[16..20].copy_from_slice(&u32::from(last.reversed).to_le_bytes());
    let on = |t: Object| (Attachment { texture: t.handle, level: 0, slice: 0, load: 0, store: 0 }, [0.0; 4]);
    s.barrier();
    s.pass(&[on(cov), on(depth)], None, None, (ow, oh), 1, 1);
    let mut current = None;
    let mut vps: Vec<[f32; 6]> = Vec::new();
    for &(pipeline, (sx, sy), c) in &items {
        if current != Some(pipeline) {
            s.render_pipeline(pipeline, 0);
            s.args(RenderStage::Fragment, (0, 0), &frag);
            s.scissors(&[[0, 0, ow, oh]]);
            current = Some(pipeline);
        }
        let r = c.pipeline.raster;
        s.raster(r.cull, r.winding, r.fill, [0.0; 3], r.clip);
        for &(ox, oy) in &cfg.samples {
            vps.clear();
            vps.extend(c.viewports.iter().map(|v| [v[0] * sx + ox, v[1] * sy + oy, v[2] * sx, v[3] * sy, v[4], v[5]]));
            s.viewports(&vps);
            s.append(&c.stream);
        }
    }
    s.end_pass();
    PASSES.fetch_add(1, Ordering::Relaxed);
    DRAWS.fetch_add(items.len() as u64, Ordering::Relaxed);
    Some(last.output)
}

/// A segment with wire passes of `size` goes to the GPU: what clears the targets before it, when it is the
/// frame's first.
pub(crate) fn submitted(size: [u32; 2]) -> Option<Stream> {
    let mut drawn = lock(&DRAWN);
    if *drawn == Some(size) {
        return None;
    }
    let (cov, depth) = targets(super::metal()?, size)?;
    *drawn = Some(size);
    let clear = |t: Object| (Attachment { texture: t.handle, level: 0, slice: 0, load: 1, store: 0 }, [0.0; 4]);
    let mut s = Stream::default();
    s.barrier();
    s.pass(&[clear(cov), clear(depth)], None, None, (size[0], size[1]), 1, 1);
    s.end_pass();
    s.barrier();
    Some(s)
}

/// Right after the upscale into `t`: what darkens its output by this frame's coverage, `None` without any.
pub(crate) fn resolve(t: &Target) -> Option<Stream> {
    static N: AtomicU64 = AtomicU64::new(0);
    *lock(&LAST) = Some(*t);
    let drawn = lock(&DRAWN).take();
    if drawn != Some(t.output) || t.input.contains(&0) || t.depth_resource_id == 0 || t.dst == 0 {
        return None;
    }
    let (cov, depth) = targets(super::metal()?, t.output)?;
    let cfg = config();
    let (sx, sy) = (t.output[0] as f32 / t.input[0] as f32, t.output[1] as f32 / t.input[1] as f32);
    let mut s = Stream::default();
    s.barrier();
    s.wire_resolve(&super::stream::WireResolve {
        coverage: cov.handle,
        wire_depth: depth.handle,
        dst: t.dst,
        size: t.output,
        gain: cfg.gain,
        bias: if t.reversed { 1.0 + cfg.bias } else { cfg.bias * 0.02 },
        color: cfg.color,
        reversed: t.reversed,
        // The upscaler's output has no jitter, the coverage has.
        shift: [cfg.jitter * t.jitter[0] * sx, cfg.jitter * t.jitter[1] * sy],
        scale: [1.0 / sx, 1.0 / sy],
        depth_resource_id: t.depth_resource_id,
    });
    s.barrier();
    let n = N.fetch_add(1, Ordering::Relaxed) + 1;
    if n == 1 || n.is_multiple_of(600) {
        tracing::info!(
            upscales = n,
            passes = PASSES.load(Ordering::Relaxed),
            wires = DRAWS.load(Ordering::Relaxed),
            dropped = DROPPED.load(Ordering::Relaxed),
            "WINMAC_WIRE_OVERLAY: wires drawn again"
        );
    }
    Some(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_main_views_wires_are_scaled_to_the_output() {
        let vp = |x, y, w, h| [x, y, w, h, 0.0, 1.0];
        assert_eq!(scale(&vp(0.0, 0.0, 960.0, 540.0), [1920, 1080]), Some((2.0, 2.0)));
        assert_eq!(scale(&vp(0.0, 540.0, 960.0, -540.0), [1920, 1080]), Some((2.0, 2.0)));
        assert!(scale(&vp(0.0, 0.0, 1344.0, 840.0), [2304, 1440]).is_some());
        assert_eq!(scale(&vp(0.0, 0.0, 512.0, 512.0), [1920, 1080]), None, "a square view");
        assert_eq!(scale(&vp(960.0, 0.0, 960.0, 540.0), [1920, 1080]), None, "not at the corner");
    }

    #[test]
    fn sample_grids_are_centred_in_the_pixel() {
        assert_eq!(sample_offsets(1), vec![(0.0, 0.0)]);
        assert_eq!(sample_offsets(4), vec![(-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25)]);
        let nine = sample_offsets(9);
        assert_eq!(nine.len(), 9);
        assert!(nine.iter().all(|&(x, y)| x.abs() < 0.5 && y.abs() < 0.5));
        assert!((nine.iter().map(|p| p.0).sum::<f32>()).abs() < 1e-5);
    }
}
