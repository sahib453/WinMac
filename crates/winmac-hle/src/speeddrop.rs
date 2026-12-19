//! `WINMAC_NO_SPEED_DROP=1` (off by default): prevents the title from lowering
//! rising texture streaming bands while the camera moves at high speed.
//!
//! During streaming ticks, the title lowers a rising texture band by one step
//! whenever camera speed (`motion_state + 0x10`) meets or exceeds the speed
//! threshold (`motion_state + 0x30`, `f32`). At driving speed, road and distant
//! surfaces are therefore pushed back down until the camera slows. Holding that
//! threshold at `1e6` disables speed-based demotion.
//!
//! A background thread polls the threshold every 2 ms, restores `1e6` if the
//! title overwrites it, and logs the rewrite count every 30 s.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::Duration;

/// The supported build's BLAKE3 hash for the built-in motion state offset.
const SUPPORTED_BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";

/// Environment variable that enables the speed-drop hold.
const SWITCH: &str = "WINMAC_NO_SPEED_DROP";

/// The threshold's value while held: no camera speed reaches it.
const HELD: f32 = 1.0e6;
/// Offset of the `f32` speed threshold inside the streaming motion state.
const THRESHOLD: usize = 0x30;
/// How often the hold checks the threshold.
const POLL: Duration = Duration::from_millis(2);
/// Seconds between diagnostic rewrite-counter log lines.
const REPORT_EVERY: u64 = 30;

/// Whether the switch asks for the hold (default: no).
fn wanted(asked: Option<&str>) -> bool {
    matches!(
        asked.map(|v| v.trim().to_ascii_lowercase()).as_deref(),
        Some("1" | "on" | "true" | "yes")
    )
}

/// `value` is not the held one (the title wrote its own back).
fn rewritten(value: f32) -> bool {
    value.to_bits() != HELD.to_bits()
}

/// Starts the hold in the image at `base` if `WINMAC_NO_SPEED_DROP=1` and
/// `blake3_hex` matches a build with a known motion state offset.
///
/// # Safety
/// `base` must be the base address of the mapped title image for `blake3_hex`.
pub unsafe fn install(blake3_hex: &str, base: usize) {
    if !wanted(std::env::var(SWITCH).ok().as_deref()) {
        return;
    }
    let motion = blake3_hex
        .eq_ignore_ascii_case(SUPPORTED_BUILD)
        .then(|| winmac_game::hooks::hooks().motion_state)
        .flatten();
    let Some(motion) = motion else {
        tracing::info!(
            "speed drop: none for this build, the title lowers rising bands at speed as before ({SWITCH})"
        );
        return;
    };
    let Some(at) = base.checked_add(motion).and_then(|a| a.checked_add(THRESHOLD)) else {
        tracing::warn!("speed drop: motion threshold address overflowed");
        return;
    };
    static REWRITES: AtomicU64 = AtomicU64::new(0);
    let started = std::thread::Builder::new()
        .name("speed drop hold".into())
        .spawn(move || {
            let mut last_report = std::time::Instant::now();
            loop {
                // SAFETY: the title's f32 global, four-byte aligned, in its mapped image.
                let now = unsafe { (at as *const f32).read_volatile() };
                if rewritten(now) {
                    REWRITES.fetch_add(1, Relaxed);
                    // SAFETY: as above; a plain store of one f32 read as a speed threshold.
                    unsafe { (at as *mut f32).write_volatile(HELD) };
                }
                if last_report.elapsed().as_secs() >= REPORT_EVERY {
                    last_report = std::time::Instant::now();
                    tracing::info!(
                        rewrites = REWRITES.swap(0, Relaxed),
                        "speed drop: threshold held, the title wrote it back this many times ({SWITCH})"
                    );
                }
                std::thread::sleep(POLL);
            }
        });
    match started {
        Ok(_) => tracing::info!(
            at = format_args!("{at:#x}"),
            "speed drop: the title's speed threshold is held at 1e6 ({SWITCH})"
        ),
        Err(error) => tracing::warn!(%error, "speed drop: the hold thread could not start"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn off_unless_asked() {
        assert!(!wanted(None));
        assert!(!wanted(Some("")));
        assert!(!wanted(Some("0")));
        assert!(!wanted(Some("off")));
        assert!(!wanted(Some("false")));
        assert!(wanted(Some("1")));
        assert!(wanted(Some(" ON ")));
        assert!(wanted(Some("true")));
        assert!(wanted(Some("yes")));
    }

    #[test]
    fn held_value_is_not_a_rewrite() {
        assert!(!rewritten(HELD));
        assert!(rewritten(30.0));
        assert!(rewritten(0.0));
        assert!(rewritten(f32::NAN));
    }

    #[test]
    fn motion_state_offset_is_aligned() {
        let motion = winmac_game::hooks::hooks()
            .motion_state
            .expect("built-in motion_state offset");
        assert_eq!((motion + THRESHOLD) % align_of::<f32>(), 0);
    }
}
