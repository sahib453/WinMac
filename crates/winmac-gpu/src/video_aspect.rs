//! Fit a full-screen 16:9 video into the title's output before presentation.

pub(crate) type Region = ([f32; 6], [u32; 4]);

/// The supported build composites the decoded picture with this vertex
/// and pixel program pair. The decoder and UI text have different pairs.
pub(crate) fn video_program(vertex: &str, pixel: &str) -> bool {
    vertex == "80cb958cde505e15" && pixel == "f9bf13c6c099ccec"
}

#[cfg(windows)]
pub(crate) fn enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("WINMAC_VIDEO_ASPECT").as_deref() == Ok("1"))
}

/// Return the viewport and scissor together. A full-screen triangle can
/// extend past the viewport, so the scissor must stop it at the bars.
pub(crate) fn fit(
    [w, h]: [u32; 2],
    viewports: &[[f32; 6]],
    scissors: &[[u32; 4]],
) -> Option<Region> {
    let &[[x, y, width, height, near, far]] = viewports else {
        return None;
    };
    let &[[left, top, sw, sh]] = scissors else {
        return None;
    };
    if w == 0
        || h == 0
        || x != 0.0
        || y != 0.0
        // A full-height movie viewport can extend past the right edge.
        // Fit to the visible target even when the scissor clips that excess.
        || !width.is_finite()
        || width < w as f32
        || height != h as f32
        || left != 0
        || top != 0
        || sw < w
        || sh < h
    {
        return None;
    }
    let fw = u64::from(w).min(u64::from(h) * 16 / 9).max(1) as u32;
    let fh = u64::from(h).min(u64::from(w) * 9 / 16).max(1) as u32;
    if (fw, fh) == (w, h) {
        return None;
    }
    let (x, y) = ((w - fw) / 2, (h - fh) / 2);
    Some((
        [x as f32, y as f32, fw as f32, fh as f32, near, far],
        [x, y, fw, fh],
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_video_composite_matches() {
        assert!(video_program("80cb958cde505e15", "f9bf13c6c099ccec"));
        assert!(!video_program("other", "f9bf13c6c099ccec"));
        assert!(!video_program("80cb958cde505e15", "other"));
    }

    #[test]
    fn fits_both_axes_and_preserves_depth() {
        for ([w, h], rect) in [
            ([1728, 1080], [0, 54, 1728, 972]),
            ([2304, 1440], [0, 72, 2304, 1296]),
            ([2560, 1080], [320, 0, 1920, 1080]),
            ([3440, 1440], [440, 0, 2560, 1440]),
            ([1470, 918], [0, 46, 1470, 826]),
            ([2561, 1080], [320, 0, 1920, 1080]),
        ] {
            let vp = [0., 0., w as f32, h as f32, 1., 0.];
            let [x, y, width, height] = rect.map(|n| n as f32);
            assert_eq!(
                fit([w, h], &[vp], &[[0, 0, w, h]]),
                Some(([x, y, width, height, 1., 0.], rect))
            );
        }
    }

    #[test]
    fn fits_a_wide_video_viewport_only_when_it_covers_the_target() {
        let size = [2304, 1440];
        let vp = [0., 0., 3840., 1440., 1., 0.];
        let full = [0, 0, 3840, 1440];
        for scissor in [[0, 0, 2304, 1440], full] {
            assert_eq!(
                fit(size, &[vp], &[scissor]),
                Some(([0., 72., 2304., 1296., 1., 0.], [0, 72, 2304, 1296]))
            );
        }
        assert_eq!(fit(size, &[vp], &[[0, 0, 2303, 1440]]), None);
        assert_eq!(fit(size, &[vp, vp], &[full]), None);
        for partial in [
            [1., 0., 3840., 1440., 1., 0.],
            [0., 0., 2303., 1440., 1., 0.],
            [0., 0., 3840., 1439., 1., 0.],
        ] {
            assert_eq!(fit(size, &[partial], &[full]), None);
        }
    }

    #[test]
    fn leaves_native_aspect_and_partial_draws_alone() {
        let v = [0., 0., 1728., 1080., 0., 1.];
        let s = [0, 0, 1728, 1080];
        let size = [1728, 1080];
        assert_eq!(
            fit(
                [1920, 1080],
                &[[0., 0., 1920., 1080., 0., 1.]],
                &[[0, 0, 1920, 1080]]
            ),
            None
        );
        assert_eq!(fit(size, &[v], &[[0, 0, 1728, 972]]), None);
        assert_eq!(fit(size, &[[0., 54., 1728., 972., 0., 1.]], &[s]), None);
        assert_eq!(fit(size, &[v, v], &[s, s]), None);
        assert_eq!(fit(size, &[], &[]), None);
    }
}
