//! `WINMAC_FULL_SUN_SHADOWS`: the sun's shadow worked out for every pixel.
//!
//! The title puts the sun's shadow on the screen in tiles of 16x16 pixels. In most of them it works out every other
//! pixel, a checkerboard that changes sides each frame, and gives the pixel beside it the same shadow wherever the two
//! are about as deep. At the corner of a post they are, but one face looks at the sun and the other does not: the edge
//! gets teeth, a row lit and a row dark, and soft shadows get dots. The title has each of these programs a second time
//! for every pixel, with the same inputs and the same list of tiles. With this on a tile's program is that one.
//!
//! `1` turns it on, `0` off; the launcher sets `1` on Apple family 10. Unset, it is on with `WINMAC_PRO_LOOK=1` ([`crate::pro_look`]).
//! The programs do not change, so nothing is compiled again. Measured on Apple family 10 (M5) only. Metal path (`WINMAC_GPU=metal`).

use std::sync::OnceLock;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Whether the sun's shadow is asked for at every pixel (read once).
pub fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = wanted(std::env::var("WINMAC_FULL_SUN_SHADOWS").ok().as_deref(), crate::pro_look::on());
        if on {
            tracing::info!("WINMAC_FULL_SUN_SHADOWS: the sun's shadow is worked out for every pixel");
        }
        on
    })
}

fn wanted(value: Option<&str>, look: bool) -> bool {
    match value.map(str::trim) {
        None | Some("") => look,
        Some(v) => v == "1",
    }
}

/// The programs for every other pixel, and each one's for every pixel.
const PAIRS: [(&str, &str); 6] = [
    ("be6ce5d849d51127", "191ecaed66eea3b1"), // CS_ShadowRenderTiledCascadesCB
    ("20b78ee12ecdb57d", "ce79e9eba7ae0348"), // CS_ShadowRenderTiledCascadesCBPPPC
    ("922e1d0ee1e19a85", "ab5455fc6abb804f"), // CS_ShadowRenderTiledCascadesAlphaCB
    ("f133e35efed2a48a", "d7db57731ada919b"), // CS_ShadowRenderTiledCascadesAlphaCBPPPC
    ("804b342cb4b9d1e9", "65de113e23fa4fdd"), // CS_ShadowRenderTiledMiscCB
    ("56f3bf2d9388e5a7", "466ec41d3f9d24c0"), // CS_ShadowRenderTiledMiscCBPPPC
];

/// The title's pipelines of the programs for every pixel, once it has made them.
static FULL: [AtomicUsize; 6] = [const { AtomicUsize::new(0) }; 6];

/// 1 to 6 for a program that works out every other pixel, 0 for any other.
pub(crate) fn half(hash: &str) -> u8 {
    PAIRS.iter().position(|(h, _)| *h == hash).map_or(0, |i| i as u8 + 1)
}

/// Which of the six programs for every pixel this is.
fn full(hash: &str) -> Option<usize> {
    PAIRS.iter().position(|(_, h)| *h == hash)
}

/// Keeps `pipeline`, which the title just made from program `hash`, if it is one for every pixel; `keep` takes a
/// reference to it, so that it stays when the title lets go of it.
pub(crate) fn note(hash: &str, pipeline: usize, keep: impl FnOnce()) {
    if on()
        && let Some(i) = full(hash)
        && FULL[i].compare_exchange(0, pipeline, Ordering::AcqRel, Ordering::Acquire).is_ok()
    {
        keep();
    }
}

/// The pipeline for every pixel to run instead of one tagged `tag` ([`half`]), once the title has made it.
pub(crate) fn instead(tag: u8) -> Option<usize> {
    let p = FULL.get(usize::from(tag).checked_sub(1)?)?.load(Ordering::Acquire);
    (p != 0 && on()).then_some(p)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn off_unless_asked_and_the_players_value_wins_over_the_look() {
        assert!(!wanted(None, false) && !wanted(Some(""), false) && !wanted(Some("0"), false) && wanted(Some(" 1 "), false));
        assert!(wanted(None, true) && wanted(Some(""), true) && !wanted(Some("0"), true) && wanted(Some("1"), true));
    }

    #[test]
    fn every_half_program_has_one_full_twin() {
        for (i, (a, b)) in PAIRS.iter().enumerate() {
            assert_eq!((half(a), full(b), half(b), full(a)), (i as u8 + 1, Some(i), 0, None));
            assert!(PAIRS.iter().filter(|p| p.0 == *a || p.1 == *b).count() == 1);
        }
        assert_eq!((half("0000000000000000"), instead(0), instead(7)), (0, None, None));
    }
}
