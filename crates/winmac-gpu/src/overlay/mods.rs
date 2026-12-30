//! An overlay that native mods draw into. A mod that hooks Direct3D 12's presents to show its menu finds none on this
//! backend; here it hands over what it wants to show instead. `winmac::mods` puts the address of [`Table`] into
//! `WINMAC_MOD_OVERLAY` before it loads the mods, so without `WINMAC_MODS` or `WINMAC_MODS_DIR` nothing here runs.
//!
//! What a mod does:
//! - it reads the address (hexadecimal, `0x...`) and checks `magic` and `version`;
//! - `size` tells the overlay's size in pixels and returns the title's window;
//! - `create`, `update` and `destroy` keep canvases: RGBA8, straight alpha, rows without gaps;
//! - `begin`, any number of `mesh`, then `end` hand over a frame, which stays until the next one. A mesh is triangles in
//!   the overlay's pixels with straight colours from 0 to 1, a canvas (0: colours only) and a clip rectangle (x, y,
//!   width, height). Everything is copied before the call returns. A frame without a mesh takes the overlay away;
//! - `pointer` says whether something is shown that the pointer works: the mouse look lets go of it meanwhile.
//!
//! One mod at a time is meant to draw. A thread of ours draws the triangles on the processor, only the part with something
//! in it, and the bridge blends that picture over what it presents. No Metal object is reached from a mod's thread.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};

const MAGIC: u32 = 0x564F_4D57;
const VERSION: u32 = 2;
const MOST_SIDE: u32 = 8192;
/// Higher drawables are drawn at half or a third of their size, and stretched.
const MOST_HEIGHT: u32 = 1440;
const THREADS: usize = 4;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Vertex {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    c: [f32; 4],
}

#[repr(C)]
pub struct Table {
    magic: u32,
    version: u32,
    size: unsafe extern "system" fn(*mut u32, *mut u32) -> usize,
    create: unsafe extern "system" fn(u32, u32) -> u32,
    update: unsafe extern "system" fn(u32, u32, u32, u32, u32, *const u8) -> u32,
    destroy: unsafe extern "system" fn(u32),
    begin: unsafe extern "system" fn(),
    mesh: unsafe extern "system" fn(u32, *const Vertex, u32, *const u32, u32, *const f32),
    end: unsafe extern "system" fn(),
    /// Whether a mod shows something the pointer works: the mouse look lets go of it meanwhile.
    pointer: unsafe extern "system" fn(u32),
}

static TABLE: Table = Table { magic: MAGIC, version: VERSION, size, create, update, destroy, begin, mesh, end, pointer };

#[derive(Clone)]
struct Canvas {
    width: u32,
    height: u32,
    texels: Vec<[u8; 4]>,
}

#[derive(Clone)]
struct Mesh {
    canvas: Option<Arc<Canvas>>,
    vertices: Vec<Vertex>,
    indices: Vec<u32>,
    clip: [f32; 4],
}

/// What the bridge shows: `pixels` (BGRA8, premultiplied, so that stretching mixes them right) at `x`, `y` of a frame of `frame` pixels.
pub(crate) struct Picture {
    pub(crate) x: u32,
    pub(crate) y: u32,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) frame: (u32, u32),
    pub(crate) pixels: Vec<u8>,
}

#[derive(Default)]
struct State {
    next: u32,
    canvases: HashMap<u32, Arc<Canvas>>,
    building: Vec<Mesh>,
    /// The newest whole frame, not drawn yet.
    ready: Option<Vec<Mesh>>,
    drawing: bool,
}

static STATE: Mutex<Option<State>> = Mutex::new(None);
static READY: Condvar = Condvar::new();
/// The newest picture (`None` in it: nothing shows any more), not given to the bridge yet.
static DRAWN: Mutex<Option<Option<Picture>>> = Mutex::new(None);
static CHANGED: AtomicBool = AtomicBool::new(false);
static SIZE: AtomicU64 = AtomicU64::new(0);
static WINDOW: AtomicUsize = AtomicUsize::new(0);
/// Whether a mod wants the pointer (bit 0), and what the bridge was last told (bit 1).
static POINTER: AtomicU8 = AtomicU8::new(0);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The table's address, as `WINMAC_MOD_OVERLAY` gives it.
pub fn table() -> String {
    format!("{:#x}", &raw const TABLE as usize)
}

/// From each present: the drawable's size and the title's window.
pub(crate) fn presented(size: (u64, u64), window: usize) {
    let (w, h) = (size.0 as u32, size.1 as u32);
    let by = h.div_ceil(MOST_HEIGHT).max(1);
    WINDOW.store(window, Ordering::Relaxed);
    let size = if w / by == 0 || h / by == 0 { 0 } else { u64::from(w / by) << 32 | u64::from(h / by) };
    if SIZE.swap(size, Ordering::Relaxed) == 0 && size != 0 {
        // A frame may have waited for it. Under the lock, so that the thread is not between its look and its sleep.
        let _state = lock(&STATE);
        READY.notify_one();
    }
}

/// Whether [`take`] has something.
pub(crate) fn wanted() -> bool {
    CHANGED.load(Ordering::Acquire)
}

pub(crate) fn take() -> Option<Option<Picture>> {
    CHANGED.store(false, Ordering::Release);
    lock(&DRAWN).take()
}

/// `change` again at the next present, as the bridge had no room for it; not if there is a newer one.
pub(crate) fn put_back(change: Option<Picture>) {
    let mut drawn = lock(&DRAWN);
    if drawn.is_none() {
        *drawn = Some(change);
        CHANGED.store(true, Ordering::Release);
    }
}

/// What the bridge must hear of the pointer, if that changed. From each present.
pub(crate) fn pointer_change() -> Option<bool> {
    match POINTER.load(Ordering::Relaxed) {
        1 => {
            POINTER.fetch_or(2, Ordering::Relaxed);
            Some(true)
        }
        2 => {
            POINTER.fetch_and(1, Ordering::Relaxed);
            Some(false)
        }
        _ => None,
    }
}

unsafe extern "system" fn pointer(want: u32) {
    if want != 0 {
        POINTER.fetch_or(1, Ordering::Relaxed);
    } else {
        POINTER.fetch_and(2, Ordering::Relaxed);
    }
}

fn frame() -> (u32, u32) {
    let v = SIZE.load(Ordering::Relaxed);
    ((v >> 32) as u32, v as u32)
}

unsafe extern "system" fn size(width: *mut u32, height: *mut u32) -> usize {
    let (w, h) = frame();
    // SAFETY: two numbers of the caller's.
    unsafe {
        *width = w;
        *height = h;
    }
    WINDOW.load(Ordering::Relaxed)
}

unsafe extern "system" fn create(width: u32, height: u32) -> u32 {
    if width == 0 || height == 0 || width > MOST_SIDE || height > MOST_SIDE {
        return 0;
    }
    let mut state = lock(&STATE);
    let s = state.get_or_insert_default();
    s.next = s.next.wrapping_add(1).max(1);
    let id = s.next;
    s.canvases.insert(id, Arc::new(Canvas { width, height, texels: vec![[0; 4]; width as usize * height as usize] }));
    id
}

unsafe extern "system" fn update(id: u32, x: u32, y: u32, width: u32, height: u32, rgba: *const u8) -> u32 {
    let mut state = lock(&STATE);
    let Some(canvas) = state.as_mut().and_then(|s| s.canvases.get_mut(&id)) else { return 0 };
    let inside = |at: u32, len: u32, most: u32| at.checked_add(len).is_some_and(|end| end <= most);
    if rgba.is_null() || !inside(x, width, canvas.width) || !inside(y, height, canvas.height) {
        return 0;
    }
    // A frame still being drawn keeps the canvas as it was.
    let canvas = Arc::make_mut(canvas);
    let (width, stride) = (width as usize, canvas.width as usize);
    for row in 0..height as usize {
        let at = (y as usize + row) * stride + x as usize;
        // SAFETY: `width * 4` bytes a row by the table's contract; bytes have no alignment.
        let from = unsafe { std::slice::from_raw_parts(rgba.add(row * width * 4).cast::<[u8; 4]>(), width) };
        canvas.texels[at..at + width].copy_from_slice(from);
    }
    1
}

unsafe extern "system" fn destroy(id: u32) {
    if let Some(s) = lock(&STATE).as_mut() {
        s.canvases.remove(&id);
    }
}

unsafe extern "system" fn begin() {
    lock(&STATE).get_or_insert_default().building.clear();
}

unsafe extern "system" fn mesh(
    canvas: u32,
    vertices: *const Vertex,
    vertex_count: u32,
    indices: *const u32,
    index_count: u32,
    clip: *const f32,
) {
    if vertices.is_null() || indices.is_null() || clip.is_null() {
        return;
    }
    // SAFETY: as many of each as said, by the table's contract; copied here.
    let (vertices, indices, clip) = unsafe {
        (
            std::slice::from_raw_parts(vertices, vertex_count as usize).to_vec(),
            std::slice::from_raw_parts(indices, index_count as usize).to_vec(),
            clip.cast::<[f32; 4]>().read_unaligned(),
        )
    };
    let mut state = lock(&STATE);
    let s = state.get_or_insert_default();
    let canvas = s.canvases.get(&canvas).cloned();
    s.building.push(Mesh { canvas, vertices, indices, clip });
}

unsafe extern "system" fn end() {
    let mut state = lock(&STATE);
    let s = state.get_or_insert_default();
    s.ready = Some(std::mem::take(&mut s.building));
    if !s.drawing {
        s.drawing = std::thread::Builder::new().name("mod-overlay".into()).spawn(draw_frames).is_ok();
    }
    READY.notify_one();
}

fn draw_frames() {
    let mut empty = true;
    loop {
        let (meshes, size) = {
            let mut state = lock(&STATE);
            loop {
                // Before the first present there is no size to draw for: the frame waits (`presented`).
                let size = frame();
                if size != (0, 0)
                    && let Some(ready) = state.as_mut().and_then(|s| s.ready.take())
                {
                    break (ready, size);
                }
                state = READY.wait(state).unwrap_or_else(PoisonError::into_inner);
            }
        };
        let started = std::time::Instant::now();
        let picture = raster(&meshes, size);
        if picture.is_none() && empty {
            continue;
        }
        if empty != picture.is_none() {
            let shows = picture.as_ref().map(|p| (p.x, p.y, p.width, p.height));
            tracing::info!(?shows, meshes = meshes.len(), ms = started.elapsed().as_secs_f32() * 1e3, "mod overlay");
        }
        empty = picture.is_none();
        *lock(&DRAWN) = Some(picture);
        CHANGED.store(true, Ordering::Release);
    }
}

/// The pixels `[x0, y0, x1, y1)` a mesh can touch: those with their middle in its clip rectangle.
fn bounds(mesh: &Mesh, frame: (u32, u32)) -> Option<[u32; 4]> {
    let mut b = [f32::MAX, f32::MAX, f32::MIN, f32::MIN];
    for v in &mesh.vertices {
        b = [b[0].min(v.x), b[1].min(v.y), b[2].max(v.x), b[3].max(v.y)];
    }
    let [cx, cy, cw, ch] = mesh.clip;
    let low = |a: f32, c: f32| a.floor().max((c - 0.5).ceil()).max(0.0) as u32;
    let high = |a: f32, c: f32, most: u32| a.ceil().min((c - 0.5).ceil()).clamp(0.0, most as f32) as u32;
    let b = [low(b[0], cx), low(b[1], cy), high(b[2], cx + cw, frame.0), high(b[3], cy + ch, frame.1)];
    (b[0] < b[2] && b[1] < b[3]).then_some(b)
}

fn raster(meshes: &[Mesh], frame: (u32, u32)) -> Option<Picture> {
    let boxes: Vec<_> = meshes.iter().map(|m| bounds(m, frame)).collect();
    let all = boxes.iter().flatten().copied().reduce(|a, b| {
        [a[0].min(b[0]), a[1].min(b[1]), a[2].max(b[2]), a[3].max(b[3])]
    })?;
    let (width, height) = ((all[2] - all[0]) as usize, (all[3] - all[1]) as usize);
    let mut pixels = vec![[0f32; 4]; width * height];
    let mut bytes = vec![0u8; width * height * 4];
    let rows = height.div_ceil(THREADS);
    let bands = Mutex::new(pixels.chunks_mut(rows * width).zip(bytes.chunks_mut(rows * width * 4)).enumerate());
    let work = || {
        loop {
            let Some((i, (band, out))) = lock(&bands).next() else { break };
            let top = all[1] + (i * rows) as u32;
            for (mesh, bounds) in meshes.iter().zip(&boxes) {
                if let Some(b) = bounds {
                    draw(mesh, *b, band, (all[0], top), width);
                }
            }
            for (p, o) in band.iter().zip(out.as_chunks_mut::<4>().0) {
                *o = [p[2], p[1], p[0], p[3]].map(|v| (v * 255.0 + 0.5) as u8);
            }
        }
    };
    std::thread::scope(|scope| {
        for _ in 1..THREADS {
            // One that cannot be made leaves its share to the others.
            let _ = std::thread::Builder::new().spawn_scoped(scope, work);
        }
        work();
    });
    Some(Picture { x: all[0], y: all[1], width: width as u32, height: height as u32, frame, pixels: bytes })
}

/// Draws `mesh` inside `bounds` into `band` (premultiplied), rows of `width` pixels whose first is `origin`.
fn draw(mesh: &Mesh, bounds: [u32; 4], band: &mut [[f32; 4]], origin: (u32, u32), width: usize) {
    let bottom = origin.1 + (band.len() / width) as u32;
    let (y0, y1) = (bounds[1].max(origin.1), bounds[3].min(bottom));
    for t in mesh.indices.as_chunks::<3>().0 {
        let Some([a, b, c]) = corners(&mesh.vertices, t) else { continue };
        let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
        if !area.is_finite() || area == 0.0 {
            continue;
        }
        // Wound one way, so that one rule says which edge owns a pixel on it.
        let (b, c, area) = if area < 0.0 { (c, b, -area) } else { (b, c, area) };
        let least = |f: fn(&Vertex) -> f32| f(a).min(f(b)).min(f(c));
        let most = |f: fn(&Vertex) -> f32| f(a).max(f(b)).max(f(c));
        let tx0 = (least(|v| v.x).max(0.0) as u32).max(bounds[0]);
        let tx1 = (most(|v| v.x).ceil().max(0.0) as u32).min(bounds[2]);
        let ty0 = (least(|v| v.y).max(0.0) as u32).max(y0);
        let ty1 = (most(|v| v.y).ceil().max(0.0) as u32).min(y1);
        // One colour of the canvas for the whole triangle, as plain shapes have it.
        let flat = a.u == b.u && b.u == c.u && a.v == b.v && b.v == c.v;
        let texel = flat.then(|| sample(mesh.canvas.as_deref(), a.u, a.v));
        let edge = |p: &Vertex, q: &Vertex| (q.x - p.x, q.y - p.y);
        let edges = [(b, edge(b, c)), (c, edge(c, a)), (a, edge(a, b))];
        for y in ty0..ty1 {
            let py = y as f32 + 0.5;
            let row = (y - origin.1) as usize * width;
            for x in tx0..tx1 {
                let px = x as f32 + 0.5;
                let w = edges.map(|(p, (dx, dy))| dx * (py - p.y) - dy * (px - p.x));
                let inside = (0..3).all(|i| {
                    let (dx, dy) = edges[i].1;
                    w[i] > 0.0 || (w[i] == 0.0 && (dy < 0.0 || (dy == 0.0 && dx > 0.0)))
                });
                if !inside {
                    continue;
                }
                let w = w.map(|w| w / area);
                let mix = |f: fn(&Vertex) -> f32| f(a) * w[0] + f(b) * w[1] + f(c) * w[2];
                let t = texel.unwrap_or_else(|| sample(mesh.canvas.as_deref(), mix(|v| v.u), mix(|v| v.v)));
                let alpha = (mix(|v| v.c[3]) * t[3]).clamp(0.0, 1.0);
                if alpha <= 0.0 {
                    continue;
                }
                let to = &mut band[row + (x - origin.0) as usize];
                let colour = [mix(|v| v.c[0]) * t[0], mix(|v| v.c[1]) * t[1], mix(|v| v.c[2]) * t[2], 1.0];
                for (to, c) in to.iter_mut().zip(colour) {
                    *to = c.clamp(0.0, 1.0) * alpha + *to * (1.0 - alpha);
                }
            }
        }
    }
}

fn corners<'a>(vertices: &'a [Vertex], t: &[u32; 3]) -> Option<[&'a Vertex; 3]> {
    Some([vertices.get(t[0] as usize)?, vertices.get(t[1] as usize)?, vertices.get(t[2] as usize)?])
}

/// The canvas at `u`, `v` (0 to 1), between its texels; white without a canvas.
fn sample(canvas: Option<&Canvas>, u: f32, v: f32) -> [f32; 4] {
    let Some(c) = canvas else { return [1.0; 4] };
    let place = |t: f32, size: u32| {
        let at = (t * size as f32 - 0.5).clamp(0.0, (size - 1) as f32);
        let low = at as usize;
        (low, (low + 1).min(size as usize - 1), at - low as f32)
    };
    let ((x0, x1, fx), (y0, y1, fy)) = (place(u, c.width), place(v, c.height));
    let at = |x: usize, y: usize| c.texels[y * c.width as usize + x].map(|b| f32::from(b) / 255.0);
    if fx == 0.0 && fy == 0.0 {
        return at(x0, y0);
    }
    // Weighed by alpha: a clear texel has no colour to lend.
    let mut sum = [0f32; 4];
    for (t, w) in [
        (at(x0, y0), (1.0 - fx) * (1.0 - fy)),
        (at(x1, y0), fx * (1.0 - fy)),
        (at(x0, y1), (1.0 - fx) * fy),
        (at(x1, y1), fx * fy),
    ] {
        let a = t[3] * w;
        sum = [sum[0] + t[0] * a, sum[1] + t[1] * a, sum[2] + t[2] * a, sum[3] + a];
    }
    if sum[3] <= 0.0 { [0.0; 4] } else { [sum[0] / sum[3], sum[1] / sum[3], sum[2] / sum[3], sum[3]] }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quad(x0: f32, y0: f32, x1: f32, y1: f32, c: [f32; 4]) -> Mesh {
        let v = |x, y, u, v| Vertex { x, y, u, v, c };
        Mesh {
            canvas: None,
            vertices: vec![v(x0, y0, 0.0, 0.0), v(x1, y0, 1.0, 0.0), v(x1, y1, 1.0, 1.0), v(x0, y1, 0.0, 1.0)],
            indices: vec![0, 1, 2, 0, 2, 3],
            clip: [0.0, 0.0, 1000.0, 1000.0],
        }
    }

    fn at(p: &Picture, x: u32, y: u32) -> [u8; 4] {
        let i = ((y - p.y) * p.width + x - p.x) as usize * 4;
        p.pixels[i..i + 4].try_into().unwrap()
    }

    #[test]
    fn only_the_part_with_something_in_it_is_a_picture() {
        let p = raster(&[quad(10.0, 20.0, 14.0, 26.0, [1.0, 0.2, 0.0, 1.0])], (100, 50)).unwrap();
        assert_eq!((p.x, p.y, p.width, p.height, p.frame), (10, 20, 4, 6, (100, 50)));
        assert!(p.pixels.as_chunks::<4>().0.iter().all(|t| *t == [0, 51, 255, 255]), "BGRA, every pixel");
        assert!(raster(&[], (100, 50)).is_none());
        assert!(raster(&[quad(-9.0, 0.0, -1.0, 5.0, [1.0; 4])], (100, 50)).is_none(), "off the screen");
    }

    #[test]
    fn the_seam_of_a_clear_quad_is_drawn_once() {
        for turned in [false, true] {
            let mut q = quad(0.0, 0.0, 16.0, 16.0, [1.0, 1.0, 1.0, 0.6]);
            if turned {
                q.indices = vec![2, 1, 0, 3, 2, 0];
            }
            let p = raster(&[q], (16, 16)).unwrap();
            assert!(p.pixels.as_chunks::<4>().0.iter().all(|t| t[3] == 153), "turned {turned}");
        }
    }

    #[test]
    fn later_meshes_lie_over_earlier_ones_inside_their_clip() {
        let mut over = quad(0.0, 0.0, 8.0, 8.0, [0.0, 0.0, 1.0, 0.6]);
        over.clip = [4.0, 0.0, 4.0, 8.0];
        let p = raster(&[quad(0.0, 0.0, 8.0, 8.0, [1.0, 0.0, 0.0, 1.0]), over], (8, 8)).unwrap();
        assert_eq!(at(&p, 1, 1), [0, 0, 255, 255]);
        assert_eq!(at(&p, 6, 6), [153, 0, 102, 255]);
    }

    #[test]
    fn a_clip_takes_the_pixels_with_their_middle_in_it() {
        for (clip, x, width) in [([4.9, 0.0, 2.0, 8.0], 5, 2), ([4.0, 0.0, 2.0, 8.0], 4, 2), ([4.5, 0.0, 1.0, 8.0], 4, 1)] {
            let mut q = quad(0.0, 0.0, 8.0, 8.0, [1.0; 4]);
            q.clip = clip;
            let p = raster(&[q], (8, 8)).unwrap();
            assert_eq!((p.x, p.width), (x, width), "{clip:?}");
            assert!(p.pixels.iter().all(|b| *b == 255));
        }
        let mut q = quad(0.0, 0.0, 8.0, 8.0, [1.0; 4]);
        q.clip = [4.6, 0.0, 0.8, 8.0];
        assert!(raster(&[q], (8, 8)).is_none(), "between two middles");
    }

    #[test]
    fn a_picture_is_premultiplied() {
        let p = raster(&[quad(0.0, 0.0, 2.0, 2.0, [1.0, 0.5, 0.0, 0.4])], (2, 2)).unwrap();
        assert_eq!(at(&p, 0, 0), [0, 51, 102, 102]);
    }

    /// The only test with the thread and its statics.
    #[test]
    fn a_frame_waits_for_a_size_and_for_room_in_the_bridge() {
        let drawn = || {
            let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
            while !wanted() {
                assert!(std::time::Instant::now() < until, "nothing drawn");
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            take().unwrap()
        };
        let send = |x1: f32| {
            let q = quad(0.0, 0.0, x1, 4.0, [1.0; 4]);
            // SAFETY: the mesh's own vectors, with their lengths.
            unsafe {
                begin();
                mesh(0, q.vertices.as_ptr(), 4, q.indices.as_ptr(), 6, q.clip.as_ptr());
                end();
            }
        };
        send(4.0);
        std::thread::sleep(std::time::Duration::from_millis(50));
        assert!(!wanted(), "no size yet");
        presented((0, 0), 0);
        presented((64, 32), 0);
        let first = drawn();
        assert_eq!(first.as_ref().map(|p| (p.width, p.frame)), Some((4, (64, 32))));
        put_back(first);
        let again = drawn();
        assert_eq!(again.as_ref().map(|p| p.width), Some(4));
        send(6.0);
        while !wanted() {
            std::thread::yield_now();
        }
        put_back(again);
        assert_eq!(drawn().map(|p| p.width), Some(6), "the newer one stays");
    }

    #[test]
    fn a_canvas_is_laid_texel_on_pixel() {
        let texels = vec![[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [9, 9, 9, 0]];
        let mut q = quad(0.0, 0.0, 2.0, 2.0, [1.0; 4]);
        q.canvas = Some(Arc::new(Canvas { width: 2, height: 2, texels }));
        let p = raster(&[q], (2, 2)).unwrap();
        assert_eq!([at(&p, 0, 0), at(&p, 1, 0), at(&p, 0, 1), at(&p, 1, 1)], [
            [0, 0, 255, 255],
            [0, 255, 0, 255],
            [255, 0, 0, 255],
            [0; 4]
        ]);
    }

    #[test]
    fn bad_input_is_left_out() {
        let mut q = quad(0.0, 0.0, 2.0, 2.0, [1.0; 4]);
        q.indices = vec![0, 1, 99, 0];
        assert!(raster(&[q], (2, 2)).unwrap().pixels.iter().all(|b| *b == 0));
        let rgba = [0u8; 16];
        // SAFETY: canvases of our own, and four texels for each update that is taken.
        unsafe {
            assert_eq!(create(0, 4), 0);
            assert_eq!(create(MOST_SIDE + 1, 4), 0);
            let id = create(4, 4);
            assert_eq!(update(id, 2, 2, 2, 2, rgba.as_ptr()), 1);
            assert_eq!(update(id, 3, 0, 2, 2, rgba.as_ptr()), 0);
            assert_eq!(update(id, u32::MAX, 0, 2, 2, rgba.as_ptr()), 0);
            destroy(id);
            assert_eq!(update(id, 0, 0, 1, 1, rgba.as_ptr()), 0);
        }
    }
}
