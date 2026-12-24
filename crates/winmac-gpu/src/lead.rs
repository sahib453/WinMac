//! `WINMAC_FRAME_LEAD=<4 to 16>` (macOS, off unless set): a frame begins, and the title reads the controller, only as long
//! before its present as it needs, with so many milliseconds to spare.
//!
//! The title waits for the frame-rate limit just before each present. Everything behind that wait runs as early as it
//! can, so a frame is finished about 30 ms before anything asks for it, and what it shows is that much older. The limit
//! stays where it is, and so do the presents; only a frame's beginning waits as well, until `lead` before the moment its
//! own present is due ([`title`]).
//!
//! How long a frame needs changes with the place and the time of day, so `lead` follows what is left over: when a present
//! goes out, the next frame's rendering has begun for so long already. The GPU starts on that frame then, so if it has
//! begun nothing is lost, and what it has begun earlier than the reserve asks for is delay. A frame that is late anywhere
//! puts `lead` up at once, and it comes down slowly. While the GPU is too slow for the limit nothing is left over, and no
//! frame is held.
//!
//! The title's clock is read before the wait, so it gets the time the wait ends at ([`title`]), on the screen's steps: the
//! world moves on evenly though a frame's beginning does not.

mod title;

use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Mutex, MutexGuard};

/// `lead` never goes over so many intervals: about what the title has on its way at most.
const MOST: f64 = 3.9;
/// How `lead` moves at each present, milliseconds: far over the reserve and near it, below it, and with the next frame not
/// begun at all. Near it, two frames of a hundred below keep the balance.
const FAR: f64 = 10.0;
const DOWN: [f64; 2] = [0.5, 0.06];
const UP: [f64; 2] = [3.0, 6.0];
/// Frames under way at most, else the title is not showing what it begins (loading).
const UNDER_WAY: u64 = 3;

struct Lead {
    /// What is to be left over, and how long before its present a frame begins; milliseconds, 0: not set yet.
    reserve: f64,
    lead: f64,
    /// The last present's frame and the tick of the limit it took.
    frame: u64,
    tick: u64,
}

impl Lead {
    /// A present goes out; the next frame's rendering began `left` ms ago, or has not (`None`).
    fn went(&mut self, left: Option<f64>, interval: f64) {
        if self.lead == 0.0 {
            self.lead = MOST * interval;
        }
        self.lead += match left {
            None => UP[1],
            Some(left) if left < self.reserve => UP[0],
            Some(left) if left < self.reserve + FAR => -DOWN[1],
            Some(_) => -DOWN[0],
        };
        self.lead = self.lead.clamp(interval, MOST * interval);
    }

    /// How long the frame after `newest` is to wait. `flip`: how long until the limit's tick that comes so many after the
    /// next one that can be taken.
    fn hold(&self, newest: u64, interval: f64, flip: impl FnOnce(u64, u64) -> f64) -> f64 {
        let under_way = newest.saturating_sub(self.frame);
        if self.lead == 0.0 || newest < self.frame || under_way > UNDER_WAY {
            return 0.0;
        }
        (flip(self.tick, under_way) - self.lead).clamp(0.0, interval)
    }
}

static LEAD: Mutex<Lead> = Mutex::new(Lead { reserve: 0.0, lead: 0.0, frame: 0, tick: 0 });
static ON: AtomicBool = AtomicBool::new(false);
/// When the frame about to begin may, on the counter; 0: at once.
static DUE: AtomicI64 = AtomicI64::new(0);

fn lead() -> MutexGuard<'static, Lead> {
    LEAD.lock().unwrap_or_else(|e| e.into_inner())
}

fn reserve(value: &str) -> Option<u32> {
    value.trim().parse().ok().filter(|&ms| ms != 0).map(|ms: u32| ms.clamp(4, 16))
}

/// Before the title runs: puts the wait into the image mapped at `base`; nothing without the switch.
///
/// # Safety
/// The title's image is mapped at `base`, whole, and none of its threads runs.
#[cfg(windows)]
pub unsafe fn find(base: usize) {
    let Some(reserve) = std::env::var("WINMAC_FRAME_LEAD").ok().and_then(|v| reserve(&v)) else { return };
    // SAFETY: the caller's.
    match unsafe { title::find(base) } {
        Ok(()) => {
            put(reserve);
            tracing::info!("WINMAC_FRAME_LEAD: a frame begins as late as it can, with {reserve} ms to spare");
        }
        Err(why) => tracing::warn!("WINMAC_FRAME_LEAD: {why}; a frame begins when the title begins it"),
    }
}

#[cfg(windows)]
fn put(reserve: u32) {
    lead().reserve = f64::from(reserve);
    ON.store(true, Ordering::Release);
}

fn on() -> bool {
    ON.load(Ordering::Acquire)
}

/// The title reads the clock for the frame about to begin: how long it is to wait, in nanoseconds. [`begins`] does it.
#[cfg(windows)]
fn hold_ns() -> i64 {
    if !on() {
        return 0;
    }
    let Some(newest) = title::newest() else { return 0 };
    let interval = crate::frame::interval().as_secs_f64() * 1e3;
    let hold = (lead().hold(newest, interval, crate::frame::flip_in_ms) * 1e6) as i64;
    DUE.store(title::now() + (i128::from(hold) * i128::from(title::rate()) / 1_000_000_000) as i64, Ordering::Relaxed);
    hold
}

/// The frame is about to begin, on the same thread: waits until it is due.
#[cfg(windows)]
fn begins() {
    let due = DUE.swap(0, Ordering::Relaxed);
    if due == 0 {
        return;
    }
    let early = -title::passed_ns(due as u64);
    if (1..=200_000_000).contains(&early) {
        std::thread::sleep(std::time::Duration::from_nanos(early as u64));
    }
}

/// A present took `tick` of the limit and waits for it now.
pub(crate) fn takes(tick: u64) {
    if on() && let Some(frame) = title::ready() {
        let mut lead = lead();
        (lead.frame, lead.tick) = (frame, tick);
    }
}

/// That wait is over, the present goes out.
pub(crate) fn goes() {
    if !on() {
        return;
    }
    let interval = crate::frame::interval().as_secs_f64() * 1e3;
    let next = lead().frame + 1;
    let left = title::renders(next).map(|began| title::passed_ns(began) as f64 / 1e6);
    lead().went(left, interval);
}

#[cfg(test)]
mod tests {
    use super::*;

    const INTERVAL: f64 = 100.0 / 3.0;
    /// A MacBook's own screen starts a picture every 4.2 ms.
    const SCREEN: f64 = 25.0 / 6.0;

    /// Numbers around 0, about two of three within 1 of it.
    struct Chance(u64);
    impl Chance {
        fn part(&mut self) -> f64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 11) as f64 / (1u64 << 53) as f64
        }
        fn around(&mut self) -> f64 {
            (0..12).map(|_| self.part()).sum::<f64>() - 6.0
        }
        /// Now and then (`often` of 1) a slow moment of `long` ms on average.
        fn slow(&mut self, often: f64, long: f64) -> f64 {
            if self.part() < often { -long * (1.0 - self.part()).ln() } else { 0.0 }
        }
    }

    #[derive(Clone, Copy)]
    struct Shown {
        begins: f64,
        made: f64,
        real: f64,
        lead: f64,
    }

    /// The title's way from a frame's beginning to the screen at 30 fps with frame generation, in ms: the update; the
    /// render thread, which has one place for a finished present; one queue in order, so the GPU gets a frame's work when
    /// the present before is out; the made picture when the GPU is done and the real one 15 ms later, on the screen's
    /// steps. With a reserve the limiter above decides when a frame begins, from what it can know then. `gpu`: the GPU's
    /// time and how much it wavers. `late`: one frame's number and its extra time on the GPU.
    fn play(reserve: Option<f64>, gpu: (f64, f64), late: Option<(usize, f64)>) -> Vec<Shown> {
        let up = |at: f64| (at / SCREEN).ceil() * SCREEN;
        let mut chance = Chance(0x9e37_79b9_7f4a_7c15);
        let mut limit = Lead { reserve: reserve.unwrap_or(0.0), lead: 0.0, frame: 0, tick: 0 };
        let (mut begins, mut render_free, mut gpu_free, mut queue_free, mut real) = (0.0f64, 0.0f64, 0.0f64, 0.0f64, 0.0f64);
        let (mut tick, mut drift, mut shown) = (0u64, 0.0, Vec::new());
        // Presents not seen by the limiter yet: when each waits for its tick, which, and when it goes out.
        let mut coming = std::collections::VecDeque::<(f64, u64, f64, u64)>::new();
        let mut starts = Vec::<f64>::new();
        for frame in 1..=6000u64 {
            let update = (17.0 + 2.0 * chance.around() + chance.slow(0.05, 7.0)).max(6.0);
            let render = (17.0 + 1.2 * chance.around() + chance.slow(0.02, 5.0)).max(8.0);
            drift = 0.97 * drift + gpu.1 * 0.243 * chance.around();
            let extra = late.filter(|&(which, _)| which as u64 == frame).map_or(0.0, |(_, ms)| ms);
            let work = gpu.0 + drift + 0.5 * chance.around() + extra;
            let start = (begins + update).max(render_free);
            starts.push(start);
            let on_gpu = (start + 1.5).max(queue_free).max(gpu_free);
            let ready = (start + render).max(queue_free + 3.0);
            tick = (tick + 1).max((ready / INTERVAL) as u64);
            let present = ready.max(tick as f64 * INTERVAL);
            let place = present.max(real);
            gpu_free = ((on_gpu + work).max(start + render + work * 0.25) + 2.7).max(place);
            let made = up(gpu_free + 0.6).max(real + SCREEN);
            real = up(made + 14.99);
            render_free = (start + render).max(queue_free) + 6.5;
            queue_free = place + 0.4;
            let mut next = start + 0.4;
            if reserve.is_some() {
                coming.push_back((ready, tick, present, frame));
                // What has happened by now, in its order.
                let mut last = (limit.frame, limit.tick);
                while let Some(&(at, tick, present, number)) = coming.front() {
                    if at <= next {
                        last = (number, tick);
                    }
                    let Some(&began) = starts.get(number as usize).filter(|_| present <= next) else { break };
                    limit.went(Some(present - began).filter(|&left| left >= 0.0), INTERVAL);
                    coming.pop_front();
                }
                (limit.frame, limit.tick) = last;
                next += limit.hold(frame, INTERVAL, |last, more| {
                    ((last + 1).max((next / INTERVAL) as u64) + more) as f64 * INTERVAL - next
                });
            }
            shown.push(Shown { begins, made, real, lead: limit.lead });
            begins = next;
        }
        shown
    }

    /// The middle frame's age when its real picture shows, the part of the pictures 16.7 ms after the one before, and of
    /// the real ones more than a screen step late.
    fn judge(shown: &[Shown]) -> (f64, f64, f64) {
        let shown = &shown[1000..];
        let mut ages: Vec<f64> = shown.iter().map(|s| s.real - s.begins).collect();
        ages.sort_by(f64::total_cmp);
        let pictures: Vec<f64> = shown.iter().flat_map(|s| [s.made, s.real]).collect();
        let part = |n: usize, of: usize| n as f64 / of as f64;
        let even = pictures.windows(2).filter(|w| (w[1] - w[0] - INTERVAL / 2.0).abs() < 1.5).count();
        let late = shown.windows(2).filter(|w| w[1].real - w[0].real > INTERVAL + SCREEN + 0.1).count();
        (ages[ages.len() / 2], part(even, pictures.len() - 1), part(late, shown.len() - 1))
    }

    #[test]
    fn a_picture_is_younger_and_as_even_while_the_gpu_keeps_up() {
        let (before, now) = (judge(&play(None, (28.0, 1.5), None)), judge(&play(Some(8.0), (28.0, 1.5), None)));
        assert!(before.0 - now.0 > 22.0, "{before:?} {now:?}");
        assert!(now.1 > 0.98 && now.2 < 0.005, "{before:?} {now:?}");
        // The nearer the GPU is to the limit the less there is to gain, and nothing is lost.
        for gpu in [(30.0, 1.5), (31.0, 1.0), (34.0, 1.5)] {
            let (before, now) = (judge(&play(None, gpu, None)), judge(&play(Some(8.0), gpu, None)));
            assert!(now.0 <= before.0 + 0.1 && now.1 > before.1 - 0.01 && now.2 < before.2 + 0.005, "{gpu:?} {before:?} {now:?}");
        }
        // More to spare: older.
        assert!(judge(&play(Some(16.0), (28.0, 1.5), None)).0 > now.0 + 5.0);
    }

    #[test]
    fn one_late_frame_puts_the_beginnings_forward_and_costs_one_picture() {
        let shown = play(Some(8.0), (28.0, 0.0), Some((3000, 25.0)));
        let gaps: Vec<f64> = shown[2990..3030].windows(2).map(|w| w[1].real - w[0].real).collect();
        assert_eq!(gaps.iter().filter(|&&gap| gap > INTERVAL + SCREEN + 0.1).count(), 1, "{gaps:?}");
        let most = |from: usize, to: usize| shown[from..to].iter().map(|s| s.lead).fold(0.0, f64::max);
        assert!(most(2999, 3010) > shown[2990].lead + 2.0, "{} {}", most(2999, 3010), shown[2990].lead);
        assert!(most(3500, 3501) < most(2999, 3010), "and back");
    }

    #[test]
    fn a_frame_is_held_only_when_it_is_known_what_for() {
        let limit = |lead, frame, tick| Lead { reserve: 8.0, lead, frame, tick };
        // The present of frame 41 took tick 90, 42 is on its way: 43 is due two ticks later.
        let flip = |last: u64, more: u64| {
            assert_eq!((last, more), (90, 1));
            40.0
        };
        assert_eq!(limit(35.0, 41, 90).hold(42, INTERVAL, flip), 5.0);
        assert_eq!(limit(60.0, 41, 90).hold(42, INTERVAL, flip), 0.0, "it should have begun");
        // Never longer than a frame.
        assert_eq!(limit(35.0, 41, 90).hold(42, INTERVAL, |_, _| 500.0), INTERVAL);
        // Before the first present, and while the title begins frames it does not show.
        assert_eq!(limit(0.0, 0, 0).hold(1, INTERVAL, |_, _| 500.0), 0.0);
        assert_eq!(limit(35.0, 41, 90).hold(45, INTERVAL, |_, _| 500.0), 0.0);
        // The first present allows all there is; nothing puts it above that or below one interval.
        let mut first = limit(0.0, 1, 1);
        first.went(None, INTERVAL);
        assert_eq!(first.lead, MOST * INTERVAL);
        (0..2000).for_each(|_| first.went(Some(100.0), INTERVAL));
        assert_eq!(first.lead, INTERVAL);
    }

    #[test]
    fn the_reserve_is_a_number_of_milliseconds() {
        assert_eq!(["8", " 12 ", "0", "", "yes", "1", "99"].map(reserve), [Some(8), Some(12), None, None, None, Some(4), Some(16)]);
    }

    /// The title's records, the limit's clock and both waits together.
    #[cfg(windows)]
    #[test]
    fn a_present_tells_when_the_next_frames_may_begin() {
        use std::sync::atomic::AtomicU64;
        use std::time::{Duration, Instant};
        let _timing = crate::frame::timing_tests();
        static RECORDS: [[AtomicU64; 18]; 16] = [const { [const { AtomicU64::new(0) }; 18] }; 16];
        let set = |frame: u64, word: usize, value: i64| RECORDS[frame as usize % 16][word].store(value as u64, Ordering::Relaxed);
        let ms = |ms: i64| ms * title::rate() / 1000;
        RECORDS.iter().for_each(|r| r[0].store(u64::MAX, Ordering::Relaxed));
        let null = std::ptr::null();
        assert_eq!(crate::frame::set_interval(null, null, 50_000, 1, 0), 0);
        title::records_for_test(Some(&RECORDS));
        put(8);
        assert_eq!(hold_ns(), 0, "no frame yet");
        // Frame 41 is ready and waits for the limit; 42 has begun, its rendering too, 30 ms before 41 goes out.
        set(41, 0, 41);
        set(41, 10, title::now());
        set(42, 0, 42);
        lead().lead = 60.0;
        set(42, 8, title::now() - ms(30));
        let mut token = 0;
        assert_eq!(crate::frame::wait(null, 2, u32::MAX, std::ptr::null(), 0, &mut token), 0);
        let told = lead().lead;
        assert!(lead().frame == 41 && told == 59.5, "{told}: enough was left");
        // 43's present is due two ticks on, 100 ms; with 50 of them it is held for the rest.
        lead().lead = 50.0;
        let (before, hold) = (Instant::now(), hold_ns());
        assert!((25_000_000..=50_000_000).contains(&hold), "{hold}");
        begins();
        assert!(before.elapsed() >= Duration::from_nanos(hold as u64 - 1_000_000), "{:?}", before.elapsed());
        // No new clock reading (loading): no wait.
        let before = Instant::now();
        begins();
        assert!(before.elapsed() < Duration::from_millis(20));
        // 42 goes out and 43's rendering has not begun.
        set(42, 10, title::now());
        assert_eq!(crate::frame::wait(null, 2, u32::MAX, std::ptr::null(), 0, &mut token), 0);
        assert_eq!(lead().lead, 50.0 + UP[1]);
        ON.store(false, Ordering::Release);
        title::records_for_test(None);
        assert_eq!(hold_ns(), 0);
    }
}
