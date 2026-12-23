//! `v_cmp_class` masks that are one comparison.

use super::super::bitcode::pred;

/// The one comparison of an f32's magnitude that `v_cmp_class` with `mask` is, if it is one: the classes of either sign
/// follow each other (zero, denormals, normals, infinity, NaN), and a mask that has them from one on, or up to one, is
/// a bound.
pub(super) fn class_range(mask: i64) -> Option<(u8, u32)> {
    const FROM: [(i64, u32); 4] = [(3, 0x7f80_0001), (516, 0x7f80_0000), (264, 0x0080_0000), (144, 1)];
    let mask = mask & 1023;
    let mut up = 0;
    FROM.iter().find_map(|&(bits, least)| {
        up |= bits;
        if mask == up {
            Some((pred::IUGE, least))
        } else if mask == 1023 & !up {
            Some((pred::IULT, least))
        } else {
            None
        }
    })
}

#[cfg(test)]
#[test]
fn class_masks_that_are_one_comparison_are_that_comparison() {
    let class = |x: u32| {
        let bit = match x & 0x7fff_ffff {
            0x7f80_0001..=0x7fbf_ffff => return 0,
            0x7fc0_0000.. => return 1,
            0x7f80_0000 => 9,
            0x0080_0000.. => 8,
            1.. => 7,
            0 => 6,
        };
        if x >> 31 != 0 { 11 - bit } else { bit }
    };
    let mut found = 0;
    for mask in 0..1024 {
        let Some((p, least)) = class_range(mask) else { continue };
        found += 1;
        for m in [0, 1, 2, 0x007f_ffff, 0x0080_0000, 0x0080_0001, 0x3f80_0000, 0x7f7f_ffff, 0x7f80_0000, 0x7f80_0001, 0x7fbf_ffff, 0x7fc0_0000, 0x7fff_ffff] {
            for x in [m, m | 1 << 31] {
                let got = if p == pred::IUGE { m >= least } else { m < least };
                assert_eq!(got, mask >> class(x) & 1 != 0, "{mask:#x} of {x:#x}");
            }
        }
    }
    assert_eq!(found, 8);
}
