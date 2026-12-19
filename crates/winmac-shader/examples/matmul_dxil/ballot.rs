use super::{bits, copy_i32, record};

type Site = (usize, usize);
const LOCKSTEP: usize = 441;
const GROUPS: [(usize, &[Site]); 9] = [
    (26837, &[(27262, 422), (28009, 421)]),
    (6405, &[(40140, 403), (40266, 399)]),
    (
        40415,
        &[
            (40442, 397),
            (40473, 396),
            (40504, 395),
            (40547, 394),
            (40584, 393),
        ],
    ),
    (40628, &[(40630, 392), (40651, 391)]),
    (40768, &[(40778, 390), (40829, 389)]),
    (40878, &[(40879, LOCKSTEP), (40891, 388)]),
    (41095, &[(41105, 385), (41156, 384)]),
    (41206, &[(41207, LOCKSTEP), (41219, 383)]),
    (6405, &[(41358, 381), (41413, 380), (41449, 379)]),
];

fn barrier(out: &mut Vec<u8>, next: usize) {
    record(out, 34, [0, 32768, 37, next + 367, next + 310, next + 311]);
}

fn read_vbr(bits: &mut &[u8]) -> Result<usize, String> {
    let mut value = 0;
    for shift in (0..32).step_by(5) {
        let group = bits.get(..6).ok_or("Truncated light instruction")?;
        *bits = &bits[6..];
        for (index, bit) in group[..5].iter().enumerate() {
            value |= (*bit as usize) << (shift + index);
        }
        if group[5] == 0 {
            return Ok(value);
        }
    }
    Err("Invalid light operand".into())
}

pub fn multi_light(source: &[u8]) -> Result<Vec<u8>, String> {
    let mut result = source[..387304].to_vec();
    let mut load = [
        0, 32768, 29, 6673, 6618, 6245, 6654, 3, 2, 1, 6619, 6619, 6619,
    ];
    let mut expected = Vec::new();
    record(&mut expected, 34, load);
    if source[387304..387506] != expected {
        return Err("Unexpected light word lookup".into());
    }
    load[7..10].copy_from_slice(&[6304 - 415, 6304 - 403, 6304 - 6300]);
    record(&mut result, 34, load);
    result.extend_from_slice(&source[387506..387602]);
    for dest in 6308..=6338 {
        copy_i32(&mut result, dest, 6306);
    }
    let mut remaining = &source[389940..];
    let mut first = [None; 3];
    let mut binding = None;
    let mut reused = 0;
    while remaining.starts_with(&[1, 1, 0, 0]) {
        let before = remaining;
        remaining = &remaining[4..];
        let opcode = read_vbr(&mut remaining)?;
        let count = read_vbr(&mut remaining)?;
        let mut args = [0; 15];
        for index in 0..count {
            let value = read_vbr(&mut remaining)?;
            if index < args.len() {
                args[index] = value;
            }
        }
        if opcode == 11 {
            first.fill(None);
            binding = None;
        }
        if opcode == 34 && count == 8 && args[..3] == [0, 32768, 18] {
            let base = args[3] - 373;
            binding = match (args[5] - base, args[6] - base) {
                (138, 348) => Some((base + 1, 0)),
                (129, 328) => Some((base + 1, 1)),
                (41, 319) => Some((base + 1, 2)),
                _ => None,
            };
        }
        if opcode == 34 && count == 15 && args[..3] == [0, 32768, 53] {
            let base = match (args[3] - args[4], args[6]) {
                (221, 4 | 5) => args[3] - 356,
                (163, 3 | 4) => args[3] - 359,
                _ => return Err("Unexpected shadow sample".into()),
            };
            let (sampler, slot) = binding.take().ok_or("Missing shadow sampler")?;
            if base - args[6] != sampler {
                return Err("Unexpected shadow sampler reference".into());
            }
            if let Some(handle) = first[slot] {
                args[6] = base - handle;
                record(&mut result, opcode, args);
                reused += 1;
                continue;
            }
            first[slot] = Some(base - args[6]);
        }
        result.extend_from_slice(&before[..before.len() - remaining.len()]);
    }
    if reused != 55 || remaining != [0, 0, 0, 0] {
        return Err(format!(
            "Unexpected shadow sampler layout ({reused} reuses, {} trailing bits)",
            remaining.len()
        ));
    }
    result.extend_from_slice(remaining);
    uniform_votes(
        &result,
        &[
            (6695, 6694),
            (7197, 7193),
            (7596, 7595),
            (7607, 7606),
            (8198, 8197),
            (8213, 8212),
            (36276, 36275),
            (37150, 37149),
            (39138, 39137),
            (39157, 39156),
        ],
    )
}

pub fn light_list(source: &[u8]) -> Result<Vec<u8>, String> {
    uniform_votes(
        source,
        &[6122, 6340, 6422, 41674, 41740].map(|base| (base, base - 1)),
    )
}

fn uniform_votes(source: &[u8], sites: &[Site]) -> Result<Vec<u8>, String> {
    let mut result = Vec::with_capacity(source.len());
    let mut cursor = 0;
    for &(base, predicate) in sites {
        let mut template = Vec::new();
        exchange_prefix(&mut template, base, predicate, LOCKSTEP);
        record(
            &mut template,
            43,
            [0, 31, base + 6 + LOCKSTEP, base + 6 + 350, base + 6 + 350],
        );
        record(&mut template, 20, [1, 3, 3, 0]);
        record(&mut template, 2, [1, base + 8 + 348, 10]);
        barrier(&mut template, base + 9);
        record(&mut template, 28, [1, base + 9 + 350, 33]);
        let start = cursor
            + source[cursor..]
                .windows(template.len())
                .position(|window| window == template)
                .ok_or_else(|| format!("Unexpected light-list vote at value {base}"))?;
        result.extend_from_slice(&source[cursor..start]);
        for offset in 0..10 {
            copy_i32(&mut result, base + offset, predicate);
        }
        cursor = start + template.len();
    }
    result.extend_from_slice(&source[cursor..]);
    Ok(result)
}

fn exchange_prefix(out: &mut Vec<u8>, base: usize, predicate: usize, slot: usize) {
    record(
        out,
        34,
        [0, 32768, 34, base + 368, base + 312, base - predicate],
    );
    record(out, 26, [1, 0]);
    record(out, 2, [base + 2 - 7, base + 2 + 331, 8]);
    record(out, 28, [1, base + 3 + 328, 36]);
    record(out, 29, [2, base + 4 + 350, 1]);
    record(out, 43, [0, 31, base + 5 + slot, base + 5 + 350, 1]);
    record(out, 44, [1, 5, 3, 0]);
    barrier(out, base + 6);
}

fn exchange(out: &mut Vec<u8>, base: usize, predicate: usize, slot: usize) -> [usize; 2] {
    exchange_prefix(out, base, predicate, slot);
    if slot == LOCKSTEP {
        record(
            out,
            43,
            [0, 31, base + 6 + slot, base + 6 + 350, base + 6 + 350],
        );
        record(out, 20, [1, 3, 3, 0]);
        record(
            out,
            43,
            [0, 31, base + 8 + slot, base + 8 + 350, base + 8 + 348],
        );
        record(out, 20, [1, 3, 3, 0]);
        record(out, 2, [3, 1, 11]);
        barrier(out, base + 11);
        [base + 7, base + 9]
    } else {
        record(out, 2, [2, base + 6 + 306, 10]);
        record(out, 2, [3, base + 7 + 348, 11]);
        record(out, 43, [0, 31, base + 8 + slot, base + 8 + 350, 2]);
        record(out, 20, [1, 3, 3, 0]);
        record(out, 43, [0, 31, base + 10 + slot, base + 10 + 350, 3]);
        record(out, 20, [1, 3, 3, 0]);
        barrier(out, base + 12);
        [base + 9, base + 11]
    }
}

fn reuse(out: &mut Vec<u8>, base: usize, masks: [usize; 2]) {
    for offset in 0..12 {
        copy_i32(out, base + offset, masks[usize::from(offset == 11)]);
    }
}

pub fn rewrite(source: &[u8], mode: &str) -> Result<Vec<u8>, String> {
    let mut result = Vec::with_capacity(source.len());
    let mut cursor = 0;
    for (predicate, sites) in GROUPS {
        let mut masks = [0; 2];
        for (index, &(base, slot)) in sites.iter().enumerate() {
            let mut template = Vec::new();
            let pair = exchange(&mut template, base, predicate, slot);
            let start = cursor
                + source[cursor..]
                    .windows(template.len())
                    .position(|window| window == template)
                    .ok_or_else(|| format!("Unmatched HairOnly exchange at value {base}"))?;
            result.extend_from_slice(&source[cursor..start]);
            if index == 0 {
                masks = pair;
                result.extend_from_slice(&template);
            } else {
                reuse(&mut result, base, masks);
            }
            cursor = start + template.len();
        }
    }
    result.extend_from_slice(&source[cursor..]);
    if mode == "ballot" {
        Ok(result)
    } else {
        Ok(probe(source, mode == "votes-after"))
    }
}

fn probe(source: &[u8], optimized: bool) -> Vec<u8> {
    let mut out = source[..56448].to_vec();
    record(&mut out, 1, [1]);
    out.extend_from_slice(&source[56476..58350]);
    record(
        &mut out,
        34,
        [0, 32768, 29, 402, 347, 11, 383, 8, 5, 348, 348, 348, 348],
    );
    out.extend_from_slice(&source[58510..77940]);
    let mut next = 348;
    let mut sums = [0; 2];
    for (group, (_, sites)) in GROUPS.iter().enumerate() {
        let shift = [350, 348, 328, 319, 317, 331, 313, 265, 343][group];
        record(&mut out, 2, [next - 35, next + shift, 8]);
        record(&mut out, 2, [1, next + 1 + 348, 10]);
        record(&mut out, 28, [1, next + 2 + 350, 33]);
        let predicate = next + 2;
        next += 3;
        let mut first = [0; 2];
        for (index, &(_, slot)) in sites.iter().enumerate() {
            let pair = if index != 0 && optimized {
                reuse(&mut out, next, first);
                [next + 9, next + 11]
            } else {
                exchange(&mut out, next, predicate, slot)
            };
            if index == 0 {
                first = pair;
            }
            next += if slot == LOCKSTEP { 11 } else { 12 };
            for part in 0..2 {
                if sums[part] == 0 {
                    sums[part] = pair[part];
                    continue;
                }
                record(&mut out, 2, [next - sums[part], next - pair[part], 0]);
                sums[part] = next;
                next += 1;
            }
        }
    }
    let mut channels = [0; 4];
    for (part, sum) in sums.into_iter().enumerate() {
        for (index, (constant, op)) in [(298, 10), (322, 8)].into_iter().enumerate() {
            record(&mut out, 2, [next - sum, next + constant, op]);
            record(&mut out, 3, [1, 4, 6]);
            channels[part * 2 + index] = next + 1;
            next += 2;
        }
    }
    let [red, green, blue, alpha] = channels.map(|channel| next - channel);
    record(
        &mut out,
        34,
        [
            0,
            32768,
            63,
            next + 352,
            next + 15,
            next - 335,
            next - 25,
            next - 28,
            next + 315,
            red,
            green,
            blue,
            alpha,
            next + 292,
        ],
    );
    record(&mut out, 10, []);
    bits(&mut out, 0, 4);
    out
}
