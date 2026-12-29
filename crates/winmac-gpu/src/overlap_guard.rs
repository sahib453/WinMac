//! `WINMAC_METAL_FRAME_OVERLAP`: how much of a frame's start (its head) may run on the GPU beside the last frame's work
//! after its upscale (its tail). The recorder writes down what each pass, dispatch and copy reads and writes ([`Entry`]).
//! Here that is compared, in submission order, with what the tail reads and writes. The first piece that conflicts, or
//! that cannot be told, ends the head: it and all after it wait for the last frame, as without the switch.
//!
//! Not seen: what a program reads through the view heap at an index it computes. The title reads its materials so, and
//! no tail writes those. Vertex, index and indirect argument buffers are not recorded either.
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

/// First byte, last byte + 1, and whether it is a texture (with memory of its own in Metal, unless it lies in the pool's
/// heap).
pub(crate) type Range = (u64, u64, bool);

#[derive(Default, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mark {
    #[default]
    None,
    Upscale,
    /// A clear of a whole depth target.
    Clear,
    Pass,
    /// The first dispatch after that clear that reads the target (`Stream::overlap_needs_depth` stands before it).
    ReadsDepth,
    /// The same, and it can read the spare target instead (`Stream::overlap_reads_spare`).
    ReadsSpare,
}

/// What one pass, dispatch or copy touches.
#[derive(Default)]
pub(crate) struct Entry {
    pub(crate) what: &'static str,
    pub(crate) mark: Mark,
    pub(crate) reads: Vec<Range>,
    pub(crate) writes: Vec<Range>,
    /// It may touch memory that is not in them.
    pub(crate) untold: bool,
    /// The same, but only buffers.
    pub(crate) untold_buffers: bool,
}

impl Entry {
    pub(crate) fn new(what: &'static str) -> Self {
        Self { what, ..Self::default() }
    }

    pub(crate) fn read(&mut self, r: Range) {
        if r.0 < r.1 && !self.reads.contains(&r) {
            self.reads.push(r);
        }
    }

    pub(crate) fn write(&mut self, r: Range) {
        if r.0 < r.1 && !self.writes.contains(&r) {
            self.writes.push(r);
        }
    }
}

pub(crate) use crate::mac_switches::metal_frame_overlap as on;

/// Whether the pool's textures share memory: then two of them at the same addresses are the same memory.
fn shared() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("WINMAC_METAL_ALIAS_SHARE"))
}

#[derive(Default)]
struct Tail {
    reads: Vec<Range>,
    writes: Vec<Range>,
    /// The depth target its upscale read.
    depth: Option<Range>,
    /// Textures written outside the recorded lists (uploads, a depth target's twin): where they start, and a bound of
    /// where they end.
    filled: Vec<(u64, u64)>,
    /// It may touch memory that is not in any of them.
    untold: bool,
}

impl Tail {
    /// The recorder writes the depth target down first. What else the upscale reads is done with when the head starts.
    fn after(upscale: &Entry) -> Self {
        let depth = upscale.reads.first().copied();
        Self { depth, reads: depth.into_iter().collect(), writes: upscale.writes.clone(), ..Self::default() }
    }
}

#[derive(Default)]
struct State {
    /// This frame's tail, once its upscale is submitted.
    tail: Option<Tail>,
    /// The last frame's, while this frame's head may still run beside it.
    last: Option<Tail>,
    /// The head has cleared the depth target: what it draws there goes to the spare one.
    cleared: bool,
    /// Upscales since the last present. With more than one the bridge cannot tell where the tail starts.
    upscales: u32,
}

static STATE: Mutex<State> = Mutex::new(State { tail: None, last: None, cleared: false, upscales: 0 });
static WHY: Mutex<Vec<(String, u64)>> = Mutex::new(Vec::new());
static FRAMES: AtomicU64 = AtomicU64::new(0);
static PIECES: AtomicU64 = AtomicU64::new(0);

fn state() -> std::sync::MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// What ended a head, counted for the log.
fn note(what: String) {
    let mut why = WHY.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(w) = why.iter_mut().find(|w| w.0 == what) {
        w.1 += 1;
    } else if why.len() < 64 {
        why.push((what, 1));
    }
}

/// A frame ends: the next piece starts the next one.
pub(crate) fn presented() {
    if !on() {
        return;
    }
    let mut s = state();
    s.last = s.tail.take();
    s.cleared = false;
    if std::mem::take(&mut s.upscales) != 1 {
        s.last = None;
    }
    if FRAMES.fetch_add(1, Ordering::Relaxed) % 600 == 599 {
        let mut why = std::mem::take(&mut *WHY.lock().unwrap_or_else(|e| e.into_inner()));
        why.sort_by_key(|w| std::cmp::Reverse(w.1));
        why.truncate(8);
        let pieces = PIECES.swap(0, Ordering::Relaxed) as f32 / 600.0;
        tracing::info!(pieces, ?why, "metal frame overlap (600 frames): pieces of a frame that ran beside the last one, and what ended them");
    }
}

/// Patches of descriptors or page tables go with the next submission. After the upscale they may be what the next
/// frame's head reads.
pub(crate) fn patched() {
    if on() && let Some(t) = state().tail.as_mut() {
        t.untold = true;
    }
}

thread_local! {
    /// What this thread has recorded since its last [`uploaded`]: the textures, and what else it wrote.
    static UPLOADS: std::cell::RefCell<(Vec<(u64, u64)>, Option<&'static str>)> = const { std::cell::RefCell::new((Vec::new(), None)) };
}

/// An upload to the texture at `range` goes ahead of the next submission.
pub(crate) fn upload(range: (u64, u64)) {
    if on() {
        UPLOADS.with_borrow_mut(|u| u.0.push(range));
    }
}

/// So does something else, which may be what the last frame reads.
pub(crate) fn upload_untold(what: &'static str) {
    if on() {
        UPLOADS.with_borrow_mut(|u| u.1 = Some(what));
    }
}

/// Those uploads are queued now. Whether they may run beside the last frame; if not, they end this frame's head.
pub(crate) fn uploaded() -> bool {
    if !on() {
        return false;
    }
    let (textures, untold) = UPLOADS.with_borrow_mut(std::mem::take);
    let s = &mut *state();
    let free = s.last.as_ref().map(|last| untold.is_none() && !last.untold && !textures.iter().any(|&t| last.touches_texture(t, shared())));
    if free == Some(false) {
        s.last = None;
        note(untold.map_or("uploads".into(), |what| format!("{what} patches with the uploads")));
    }
    if let Some(t) = s.tail.as_mut() {
        t.untold |= untold.is_some();
        t.filled.extend_from_slice(&textures);
    }
    free == Some(true)
}

/// A submission copies the depth texture at `range` from or to its writable twin before it runs.
pub(crate) fn twin(range: (u64, u64)) {
    if on() && let Some(t) = state().tail.as_mut() {
        t.filled.push(range);
    }
}

/// Ends this frame's head: work goes first that no entry tells of.
pub(crate) fn end(why: &str) {
    if state().last.take().is_some() {
        note(why.into());
    }
}

fn meets(a: Range, b: Range, shared: bool) -> bool {
    let over = a.0 < b.1 && b.0 < a.1;
    match (a.2, b.2) {
        (false, false) => over,
        (true, true) if !shared => (a.0, a.1) == (b.0, b.1),
        (true, true) => over,
        _ => shared && over,
    }
}

/// Whether `r` meets the texture of [`Tail::filled`]. Its end is a bound, so without shared memory the start decides.
fn meets_filled(r: Range, t: (u64, u64), shared: bool) -> bool {
    if shared { r.0 < t.1 && t.0 < r.1 } else { r.2 && r.0 == t.0 }
}

impl Tail {
    fn touches_texture(&self, t: (u64, u64), shared: bool) -> bool {
        self.reads.iter().chain(&self.writes).any(|&r| meets_filled(r, t, shared))
            || self.filled.iter().any(|&f| if shared { f.0 < t.1 && t.0 < f.1 } else { f.0 == t.0 })
    }
}

/// Whether work marked `next` ([`piece`]) can go into one submission with work before it marked `before`. The bridge takes
/// a submission as a whole: beside the last frame or not, and into the spare depth target or not, so what comes before the
/// clear stays out of the one that has it.
pub(crate) fn one_submission(before: Option<bool>, next: Option<bool>) -> bool {
    match (before, next) {
        (None, None) | (Some(true), Some(_)) => true,
        (Some(false), next) => next == Some(false),
        (Some(true), None) | (None, Some(_)) => false,
    }
}

/// The title keeps the scene's data and the constants of the frames in flight in one large buffer, and a program that
/// scatters into that has a view of all of it. Compared byte for byte around such submissions: over 110 frames, walking,
/// none changed the last frame's constants.
fn scatter(w: Range, r: Range) -> bool {
    !w.2 && !r.2 && w.1 - w.0 >= 64 << 20 && r.1 - r.0 < 1 << 18
}

/// What a list's stream says of itself (`Stream::unrecorded`).
#[derive(Clone, Copy, Default)]
pub(crate) struct Told {
    /// It has commands other than barriers.
    pub(crate) commands: bool,
    /// The first command that no entry tells of, and the first before the head's last dispatch.
    pub(crate) untold: Option<u64>,
    pub(crate) untold_in_head: Option<u64>,
}

/// Why `entries` cannot run beside `last`; else whether they draw into the spare depth target. The second: whether the
/// head ends inside them.
fn beside(last: &Tail, cleared: &mut bool, entries: &[Entry], shared: bool) -> Result<(bool, bool), String> {
    let mut to_spare = false;
    let mut live_attached = false;
    if last.untold && entries.iter().any(|e| e.untold || !e.reads.is_empty() || !e.writes.is_empty()) {
        return Err("the last frame touches memory that cannot be told".into());
    }
    for e in entries {
        if e.mark == Mark::ReadsDepth && *cleared {
            return Ok((to_spare, true));
        }
        if e.untold || e.untold_buffers {
            return Err(format!("{} touches memory that cannot be told", e.what));
        }
        for &w in &e.writes {
            if last.depth == Some(w) {
                *cleared |= e.mark == Mark::Clear;
                if *cleared && matches!(e.mark, Mark::Clear | Mark::Pass) {
                    if live_attached {
                        return Err(format!("{} clears the depth that an earlier pass of its list tests against", e.what));
                    }
                    to_spare = true;
                    continue;
                }
            }
            if last.reads.iter().any(|&r| meets(w, r, shared) && !scatter(w, r)) {
                return Err(format!("{} writes what the last frame reads", e.what));
            }
            if last.writes.iter().any(|&r| meets(w, r, shared)) {
                return Err(format!("{} writes what the last frame writes", e.what));
            }
            if last.filled.iter().any(|&t| meets_filled(w, t, shared)) {
                return Err(format!("{} writes a texture the last frame filled", e.what));
            }
        }
        for &r in &e.reads {
            if last.writes.iter().any(|&w| meets(w, r, shared)) {
                return Err(format!("{} reads what the last frame writes", e.what));
            }
            if last.filled.iter().any(|&t| meets_filled(r, t, shared)) {
                return Err(format!("{} reads a texture the last frame filled", e.what));
            }
            live_attached |= e.mark == Mark::Pass && last.depth == Some(r);
            // (It is in the spare one, not where a read finds it.)
            if *cleared && last.depth == Some(r) && e.mark != Mark::ReadsSpare {
                return Err(format!("{} reads the depth", e.what));
            }
        }
    }
    Ok((to_spare, false))
}

/// The next piece in submission order. `Some`: it may run beside the last frame, and whether it draws into the spare
/// depth target. `wires`: `WINMAC_WIRE_OVERLAY` adds a pass of its own to it.
pub(crate) fn piece(entries: &[Entry], told: Told, wires: bool) -> Option<bool> {
    /// Over the upscale's output, reading the depth: both are in the tail already.
    const WIRE_RESOLVE: u64 = crate::metal::stream::Kind::WireResolve as u64;
    let mut guard = state();
    let s = &mut *guard;
    let mut out = None;
    if let Some(last) = &s.last {
        let found = if !told.commands {
            Ok((false, false))
        } else if wires {
            Err("wires".into())
        } else if let Some(kind) = told.untold_in_head {
            Err(format!("command {kind}"))
        } else if entries.is_empty() {
            Err("a piece that does not say what it touches".into())
        } else {
            beside(last, &mut s.cleared, entries, shared())
        };
        match found {
            Ok((to_spare, ends)) => {
                out = Some(to_spare);
                PIECES.fetch_add(u64::from(told.commands), Ordering::Relaxed);
                if ends {
                    s.last = None;
                }
            }
            Err(why) => {
                note(why);
                s.last = None;
            }
        }
    }
    for e in entries {
        if e.mark == Mark::Upscale {
            s.upscales += 1;
            s.tail = Some(Tail::after(e));
        } else if let Some(t) = s.tail.as_mut() {
            t.reads.extend_from_slice(&e.reads);
            t.writes.extend_from_slice(&e.writes);
            t.untold |= e.untold;
            if e.untold_buffers {
                t.writes.push((0, u64::MAX, false));
            }
        }
    }
    if told.untold.is_some_and(|kind| kind != WIRE_RESOLVE)
        && let Some(t) = s.tail.as_mut()
    {
        t.untold = true;
    }
    out
}

/// Whether a translated program that writes through the heap at computed indices can write a texture there: it has to have
/// a texture store or an atomic for that. Its bitcode spells the names of what it calls, six bits at a time
/// (`winmac_shader::emit`); one that does not say so, made by another compiler, may.
pub(crate) fn may_store_texture(dxil: &[u8]) -> bool {
    !spells(dxil, "dx.op.") || spells(dxil, "textureSt") || spells(dxil, "op.atomic")
}

/// Whether the bitcode has `word` (up to 10 characters) as characters of a record that is not abbreviated.
fn spells(code: &[u8], word: &str) -> bool {
    let (mut want, mut bits) = (0u128, 0);
    for c in word.bytes().map(u128::from) {
        want |= (c & 31 | 32 | c >> 5 << 6) << bits;
        bits += 12;
    }
    let mut seen = 0u128;
    code.iter().any(|&byte| {
        (0..8).any(|i| {
            seen = seen >> 1 | u128::from(byte >> i & 1) << (bits - 1);
            seen == want
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEPTH: Range = (0x1000, 0x2000, true);

    /// `name` as six-bit characters, `at` bits into the code.
    fn spelled(names: &[&str], at: usize) -> Vec<u8> {
        let mut bits = vec![false; at];
        for c in names.iter().flat_map(|n| n.bytes()) {
            bits.extend([c & 31 | 32, c >> 5].iter().flat_map(|v| (0..6).map(move |i| v >> i & 1 != 0)));
        }
        bits.chunks(8).map(|b| b.iter().enumerate().fold(0, |v, (i, &on)| v | u8::from(on) << i)).collect()
    }

    #[test]
    fn only_a_program_that_can_store_a_texture_may() {
        for at in 0..8 {
            assert!(!may_store_texture(&spelled(&["dx.op.rawBufferStore.i32", "dx.op.textureLoad.f32"], at)));
            assert!(may_store_texture(&spelled(&["dx.op.rawBufferStore.i32", "dx.op.textureStore.f32"], at)));
            assert!(may_store_texture(&spelled(&["dx.op.atomicBinOp.i32"], at)));
        }
        assert!(may_store_texture(b"dx.op.rawBufferStore.i32"), "names written another way tell nothing");
    }

    #[test]
    fn a_tail_that_may_write_any_buffer_leaves_textures_alone() {
        let last = Tail { writes: vec![(0, u64::MAX, false)], ..Tail::default() };
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[OTHER], &[])], false).is_ok());
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[BUFFER], &[])], false).is_err());
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[OTHER], &[])], true).is_err());
    }
    const OTHER: Range = (0x8000, 0x9000, true);
    const BUFFER: Range = (0x1000, 0x1100, false);

    fn entry(mark: Mark, reads: &[Range], writes: &[Range]) -> Entry {
        Entry { what: "x", mark, reads: reads.to_vec(), writes: writes.to_vec(), ..Entry::default() }
    }

    fn tail() -> Tail {
        Tail { reads: vec![DEPTH, BUFFER], writes: vec![OTHER], depth: Some(DEPTH), ..Tail::default() }
    }

    fn run(entries: &[Entry], shared: bool) -> Result<(bool, bool), ()> {
        beside(&tail(), &mut false, entries, shared).map_err(|_| ())
    }

    #[test]
    fn work_on_other_memory_runs_beside() {
        assert_eq!(run(&[entry(Mark::None, &[(0x5000, 0x6000, false)], &[(0x6000, 0x7000, true)])], false), Ok((false, false)));
        // Both only read it.
        assert_eq!(run(&[entry(Mark::None, &[DEPTH, BUFFER], &[])], false), Ok((false, false)));
    }

    #[test]
    fn a_conflict_ends_it() {
        assert!(run(&[entry(Mark::None, &[OTHER], &[])], false).is_err());
        assert!(run(&[entry(Mark::None, &[], &[OTHER])], false).is_err());
        assert!(run(&[entry(Mark::None, &[], &[(0x10ff, 0x1200, false)])], false).is_err());
        assert!(run(&[Entry { untold: true, ..entry(Mark::None, &[], &[]) }], false).is_err());
    }

    #[test]
    fn textures_at_one_address_meet_only_where_they_share_memory() {
        let half = entry(Mark::None, &[], &[(0x8000, 0x8800, true)]);
        assert!(run(std::slice::from_ref(&half), false).is_ok());
        assert!(run(&[half], true).is_err());
        let buffer = entry(Mark::None, &[(0x8000, 0x8001, false)], &[]);
        assert!(run(std::slice::from_ref(&buffer), false).is_ok());
        assert!(run(&[buffer], true).is_err());
    }

    #[test]
    fn the_depth_goes_to_the_spare_target_once_it_is_cleared() {
        let pass = || entry(Mark::Pass, &[], &[DEPTH]);
        let clear = || entry(Mark::Clear, &[], &[DEPTH]);
        assert!(run(&[pass()], false).is_err(), "it would draw over what the last frame reads");
        assert_eq!(run(&[clear(), pass()], false), Ok((true, false)));
        assert!(run(&[clear(), entry(Mark::None, &[DEPTH], &[])], false).is_err(), "a read finds the last frame's");
        assert_eq!(run(&[clear(), pass(), entry(Mark::ReadsSpare, &[DEPTH], &[])], false), Ok((true, false)));
        // All after the reader waits, so what it touches does not count.
        assert_eq!(run(&[clear(), entry(Mark::ReadsDepth, &[DEPTH], &[]), entry(Mark::None, &[], &[OTHER])], false), Ok((true, true)));
    }

    #[test]
    fn the_tail_starts_with_the_upscales_depth_and_output() {
        let t = Tail::after(&entry(Mark::Upscale, &[DEPTH, (0x3000, 0x4000, true)], &[OTHER]));
        assert_eq!((t.depth, t.reads, t.writes), (Some(DEPTH), vec![DEPTH], vec![OTHER]));
    }

    #[test]
    fn an_end_that_cannot_be_told_stops_textures_and_buffers() {
        let last = Tail { untold: true, ..Tail::default() };
        for r in [OTHER, BUFFER] {
            assert!(beside(&last, &mut false, &[entry(Mark::Clear, &[], &[r])], false).is_err());
            assert!(beside(&last, &mut false, &[entry(Mark::None, &[r], &[])], false).is_err());
        }
    }

    #[test]
    fn a_texture_filled_outside_the_lists_is_met_by_its_start() {
        let last = Tail { filled: vec![(0x8000, 0x90000)], ..Tail::default() };
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[OTHER], &[])], false).is_err());
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[(0x8800, 0x9000, true)], &[])], false).is_ok());
        assert!(beside(&last, &mut false, &[entry(Mark::None, &[(0x8800, 0x9000, true)], &[])], true).is_err());
        assert!(tail().touches_texture((0x8000, 0x90000), false));
        assert!(!tail().touches_texture((0x1100, 0x90000), false));
    }

    #[test]
    fn a_pass_against_the_live_depth_stays_out_of_the_clears_submission() {
        assert!(one_submission(None, None) && one_submission(Some(true), Some(false)) && one_submission(Some(true), Some(true)));
        assert!(!one_submission(Some(false), Some(true)));
        for m in [Some(false), Some(true)] {
            assert!(!one_submission(None, m) && !one_submission(m, None));
        }
        let read = entry(Mark::Pass, &[DEPTH], &[]);
        assert!(run(&[read, entry(Mark::Clear, &[], &[DEPTH])], false).is_err());
    }

    #[test]
    fn a_view_of_the_whole_scene_buffer_does_not_meet_small_constants() {
        let last = Tail { reads: vec![(0x100_0000, 0x100_0100, false)], ..Tail::default() };
        let big = entry(Mark::None, &[], &[(0, 128 << 20, false)]);
        assert!(beside(&last, &mut false, &[big], false).is_ok());
        let small = entry(Mark::None, &[], &[(0, 32 << 20, false)]);
        assert!(beside(&last, &mut false, &[small], false).is_err());
    }
}
