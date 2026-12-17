//! mac: what the settings menu (`winmac_hle::settings`) changes on the
//! native Metal backend while the title runs: MetalFX frame interpolation,
//! the present filter and the frame-rate counter, each read once from the
//! environment by the bridge until now. Asked for from any thread; the
//! presenting thread gives what is asked to the bridge ahead of its next
//! present (tools/macos/metal-bridge.sh, entry 18, op 2), so the bridge
//! changes them between two presents and on the thread that presents.
//! The lighting choice (`WINMAC_LIVE_RT`) is not the bridge's: command-list
//! recording reads it, and it changes at the title's present.


use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

/// One of the bridge's options, by its number there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Live {
    /// MetalFX frame interpolation: 0 off, 1 on.
    FrameGeneration = 0,
    /// The frame-rate counter: 0 off, 1 on.
    FrameCounter = 1,
    /// The present filter: 0 nearest, 1 linear, 2 MetalFX spatial.
    PresentFilter = 2,
    /// Frame interpolation's mended motion vectors and real camera: 0 off, 1 on.
    FrameGenerationClean = 3,
}

const OPTIONS: usize = 4;
/// Nothing asked, or nothing answered yet.
const NONE: u32 = u32::MAX;

/// What is asked and not yet given to the bridge.
static ASKED: [AtomicU32; OPTIONS] = [const { AtomicU32::new(NONE) }; OPTIONS];
/// The one thing a present reads while nothing is asked.
static PENDING: AtomicBool = AtomicBool::new(false);
/// What the bridge last answered: the value in the low byte, and 0x100
/// when this Mac has the option.
static ANSWERED: [AtomicU32; OPTIONS] = [const { AtomicU32::new(NONE) }; OPTIONS];

impl Live {
    /// The value that means "as the environment says" to the bridge.
    const fn environment(self) -> u32 {
        match self {
            Live::FrameGeneration | Live::FrameCounter | Live::FrameGenerationClean => 2,
            Live::PresentFilter => 3,
        }
    }
}

/// Asks for `option` to be `value` from the next present on; `None`: as
/// the option's environment variable says (the launcher's choice).
pub fn ask(option: Live, value: Option<u32>) {
    ASKED[option as usize].store(value.unwrap_or(option.environment()), Ordering::Release);
    PENDING.store(true, Ordering::Release);
}

/// mac, `WINMAC_LIVE_RT=0|1` (unset: no live switch; tools/macos/rays.sh documents it): the
/// launcher prepares both lighting paths, hardware rays and the stand-ins (estimated lighting), and
/// the settings menu switches between them while the title runs. The value is the path the title
/// starts with; the menu's choice (`hardware_rt` in settings.ini) wins from the first present.
/// While the stand-ins run, the title's structures go on being built, so switching back is at once.
/// Bit 0 of `requested` and `active` is hardware rays, the bits above it the rebuild interval of
/// refitted bottom levels (`WINMAC_METAL_RT_REBUILD_EVERY`, `crate::metal::rt`): both take effect
/// together at the title's present ([`latch_lighting`]), so recording never sees half a change.
struct Lighting {
    /// `WINMAC_LIVE_RT` is 0 or 1.
    available: bool,
    /// `WINMAC_LIVE_RT=1`: what the menu's "default" means.
    on_at_start: bool,
    /// `WINMAC_METAL_RT_REBUILD_EVERY`: what the menu's "default" means.
    interval: u32,
    requested: AtomicU64,
    active: AtomicU64,
}

impl Lighting {
    fn from_environment(mode: Option<&str>, every: Option<&str>) -> Self {
        let mode = mode.map(str::trim);
        let on_at_start = mode == Some("1");
        let interval = every.and_then(|v| v.trim().parse::<u32>().ok()).unwrap_or(0);
        let initial = (u64::from(interval) << 1) | u64::from(on_at_start);
        Lighting {
            available: matches!(mode, Some("0" | "1")),
            on_at_start,
            interval,
            requested: AtomicU64::new(initial),
            active: AtomicU64::new(initial),
        }
    }

    fn ask_rays(&self, on: Option<bool>) {
        let bit = u64::from(on.unwrap_or(self.on_at_start));
        let _ = self.requested.fetch_update(Ordering::AcqRel, Ordering::Acquire, |old| Some((old & !1) | bit));
    }

    fn ask_interval(&self, every: Option<u32>) {
        let bits = u64::from(every.unwrap_or(self.interval)) << 1;
        let _ = self.requested.fetch_update(Ordering::AcqRel, Ordering::Acquire, |old| Some((old & 1) | bits));
    }

    /// Makes what is asked what runs; whether anything changed.
    #[cfg(any(windows, test))]
    fn latch(&self) -> bool {
        let next = self.requested.load(Ordering::Acquire);
        self.active.swap(next, Ordering::AcqRel) != next
    }
}

fn lighting() -> &'static Lighting {
    static RT: std::sync::OnceLock<Lighting> = std::sync::OnceLock::new();
    RT.get_or_init(|| {
        Lighting::from_environment(
            std::env::var("WINMAC_LIVE_RT").ok().as_deref(),
            std::env::var("WINMAC_METAL_RT_REBUILD_EVERY").ok().as_deref(),
        )
    })
}

/// Asks for hardware rays on (`Some(true)`) or the stand-ins (`Some(false)`) from the next present;
/// `None`: as `WINMAC_LIVE_RT` says. Nothing changes where the launcher prepared only one path.
pub fn ask_hardware_rt(on: Option<bool>) {
    lighting().ask_rays(on);
}

/// Asks for refitted bottom levels to be rebuilt every `every` eligible updates (0: never) from the
/// next present; `None`: as `WINMAC_METAL_RT_REBUILD_EVERY` says.
pub fn ask_rt_rebuild(every: Option<u32>) {
    lighting().ask_interval(every);
}

/// Whether hardware rays run (`Some(true)`) or the stand-ins (`Some(false)`), where the launcher
/// prepared both (`WINMAC_LIVE_RT=0|1`); `None` where it did not, and its switches alone decide.
pub fn hardware_rt() -> Option<bool> {
    let rt = lighting();
    rt.available.then(|| rt.active.load(Ordering::Acquire) & 1 != 0)
}

/// What the menu last asked of [`hardware_rt`], for its status line (it runs from the next present).
pub fn hardware_rt_asked() -> Option<bool> {
    let rt = lighting();
    rt.available.then(|| rt.requested.load(Ordering::Acquire) & 1 != 0)
}

/// The rebuild interval of refitted bottom levels that runs (0: refits are never rebuilt).
pub fn rt_rebuild() -> u32 {
    (lighting().active.load(Ordering::Acquire) >> 1) as u32
}

/// Whether bottom-level updates are Metal refits (`WINMAC_METAL_RT_REFIT=1`): the rebuild interval
/// does nothing without them.
pub fn rt_refits() -> bool {
    crate::mac_switches::metal_rt_refit()
}

/// Called at the title's present, before the frame is given to the bridge: what the menu asked of
/// the lighting runs from here on.
#[cfg(windows)]
pub(crate) fn latch_lighting() {
    if lighting().latch() {
        tracing::info!(hardware_rt = ?hardware_rt(), rebuild_every = rt_rebuild(), "live lighting changed");
    }
}

/// What the bridge last said `option` is, and whether this Mac has it;
/// `None` before the first present after something was asked of it.
pub fn state(option: Live) -> Option<(u32, bool)> {
    match ANSWERED[option as usize].load(Ordering::Acquire) {
        NONE => None,
        v => Some((v & 0xFF, v & 0x100 != 0)),
    }
}

/// The title's frame reset begins (no caller at present: a hook of the title's frame reset would call it): the
/// render targets it gives up from here on may be released once nothing
/// uses them (`WINMAC_METAL_TARGET_EVICT`, `crate::metal::texture`).
pub fn frame_reset_begins() {
    #[cfg(windows)]
    crate::metal::texture::frame_reset_begins();
}

/// Asked by the settings menu before a change that makes the title reset
/// its frame (a row marked "now, resets", the upscaler's mode): `Some` with
/// a line for the panel when the change is refused, the device having too
/// little memory left for the title's old and new render targets together
/// (`WINMAC_METAL_GOVERNOR=1`, `crate::metal::governor`). `None`: go on.
pub fn reset_refused() -> Option<String> {
    #[cfg(windows)]
    return crate::metal::governor::reset_refusal();
    #[cfg(not(windows))]
    None
}

/// Whether anything asked waits for the bridge.
pub(crate) fn pending() -> bool {
    PENDING.load(Ordering::Acquire)
}

/// What waits for the bridge: each option's number and the value asked.
pub(crate) fn take() -> Vec<(u64, u64)> {
    PENDING.store(false, Ordering::Release);
    (0..OPTIONS)
        .filter_map(|i| match ASKED[i].swap(NONE, Ordering::AcqRel) {
            NONE => None,
            v => Some((i as u64, u64::from(v))),
        })
        .collect()
}

/// The bridge's answer for option `slot`.
pub(crate) fn answered(slot: u64, value: u64, ok: bool) {
    if let Some(a) = ANSWERED.get(slot as usize) {
        a.store((value as u32 & 0xFF) | if ok { 0x100 } else { 0 }, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_asked_is_taken_once_and_default_is_the_environments_value() {
        // One test owns the statics.
        assert!(!pending());
        ask(Live::FrameGeneration, Some(1));
        ask(Live::PresentFilter, None);
        ask(Live::FrameGeneration, Some(0));
        assert!(pending());
        assert_eq!(take(), vec![(0, 0), (2, 3)]);
        assert!(!pending());
        assert!(take().is_empty());
        assert_eq!(state(Live::FrameGeneration), None);
        answered(0, 1, true);
        answered(2, 1, false);
        answered(9, 1, true);
        assert_eq!(state(Live::FrameGeneration), Some((1, true)));
        assert_eq!(state(Live::PresentFilter), Some((1, false)));
        assert_eq!(state(Live::FrameCounter), None);
    }

    #[test]
    fn the_lighting_asked_runs_only_from_the_next_latch() {
        let rt = Lighting::from_environment(Some("1"), Some("8"));
        assert!(rt.available && rt.on_at_start);
        let active = |rt: &Lighting| rt.active.load(Ordering::Acquire);
        assert_eq!(active(&rt), (8 << 1) | 1);
        rt.ask_rays(Some(false));
        rt.ask_interval(Some(0));
        assert_eq!(active(&rt), (8 << 1) | 1);
        assert!(rt.latch());
        assert_eq!(active(&rt), 0);
        assert!(!rt.latch());
        // Default: the launcher's values back.
        rt.ask_rays(None);
        rt.ask_interval(None);
        assert!(rt.latch());
        assert_eq!(active(&rt), (8 << 1) | 1);
        // Hardware rays asked keep the interval, and the other way.
        rt.ask_interval(Some(16));
        rt.ask_rays(Some(false));
        rt.latch();
        assert_eq!(active(&rt), 16 << 1);

        let unset = Lighting::from_environment(None, None);
        assert!(!unset.available && !unset.on_at_start);
        assert_eq!(unset.active.load(Ordering::Acquire), 0);
        assert!(!Lighting::from_environment(Some("yes"), None).available);
        assert!(Lighting::from_environment(Some(" 0 "), None).available);
    }
}
