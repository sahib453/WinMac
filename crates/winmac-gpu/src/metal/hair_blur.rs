//! mac: `WINMAC_HAIR_BLUR=<0..1>` (1 unless set): how much of the title's blur over hair is left.
//!
//! The title draws hair as a pattern of dots and hides the dots with a blur after its upscale: it finds the tiles with
//! hair in them, blurs those into a smaller target (one program near, one further away) and copies the result back over
//! the picture. The blur takes brows, lashes and beard with it, and on a face that is small on the screen the eyes too:
//! faces look softer than all around them. MetalFX already evens out most of the dots, so less of it is enough.
//!
//! In between, the copy is blended with the picture behind it by a constant. At 0 the blur and the copy are not recorded.
//! The programs are told by their hashes: in a build of the title with other ones nothing changes.

use std::sync::OnceLock;

/// `PS_SingleDrawBlurLowMaskUpscale2x` and `3x`: the blur into the smaller target.
const BLURS: [&str; 2] = ["3c0e984537499224", "f727a54090bff05e"];
/// `PS_HairCopy`: the blurred tiles back over the picture.
const COPY: &str = "f79e8a2e8c379374";

fn parse(value: Option<&str>) -> Option<f32> {
    value?.trim().parse::<f32>().ok().filter(|v| (0.0..1.0).contains(v))
}

/// How much of the blur is left; `None`: all of it, as the title has it.
pub(crate) fn left() -> Option<f32> {
    static LEFT: OnceLock<Option<f32>> = OnceLock::new();
    *LEFT.get_or_init(|| {
        let left = parse(std::env::var("WINMAC_HAIR_BLUR").ok().as_deref());
        if let Some(left) = left {
            tracing::info!(left, "WINMAC_HAIR_BLUR: less of the title's blur over hair");
        }
        left
    })
}

/// What a pipeline with the pixel program `hash` is to the blur with `left` of it kept: `None` when nothing, else how
/// much of what it draws counts (0: its draws are left out).
pub(crate) fn share(hash: &str, left: Option<f32>) -> Option<f32> {
    let left = left?;
    (hash == COPY || left == 0.0 && BLURS.contains(&hash)).then_some(left)
}

/// The blend word of the copy: `title`'s, blended by the constant. `None` if the title blends it already.
pub(crate) fn blended(title: u64) -> Option<u64> {
    const BLEND_COLOR: u64 = 11; // MTLBlendFactorBlendColor
    const ONE_MINUS_BLEND_COLOR: u64 = 12;
    let by_constant = [BLEND_COLOR, ONE_MINUS_BLEND_COLOR, 0];
    (title & 1 == 0).then(|| super::blend_word(true, by_constant, by_constant, title >> 27 & 15))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_less_of_the_blur_can_be_asked_for() {
        assert_eq!((parse(Some("0")), parse(Some(" 0.4 "))), (Some(0.0), Some(0.4)));
        for own in [None, Some(""), Some("1"), Some("-0.1"), Some("2"), Some("nan"), Some("on")] {
            assert_eq!(parse(own), None, "{own:?}");
        }
    }

    #[test]
    fn the_blur_is_left_out_only_when_none_of_it_is_kept() {
        assert_eq!((share(COPY, Some(0.4)), share(BLURS[0], Some(0.4))), (Some(0.4), None));
        assert_eq!((share(COPY, Some(0.0)), share(BLURS[1], Some(0.0))), (Some(0.0), Some(0.0)));
        assert_eq!((share(COPY, None), share("0123456789abcdef", Some(0.0))), (None, None));
    }

    #[test]
    fn the_copy_keeps_its_write_mask() {
        let title = super::super::blend_word(false, [1, 0, 0], [1, 0, 0], 7);
        assert_eq!(blended(title), Some(super::super::blend_word(true, [11, 12, 0], [11, 12, 0], 7)));
        assert_eq!(blended(title | 1), None);
    }
}
