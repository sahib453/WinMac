//! The title's graphics settings block: the `0x6F8` bytes `frame_settings_mgr_apply` commits
//! (`crate::hooks::Hooks::settings_apply`), and switches that write chosen fields of it before it is
//! applied. Field names, offsets and the presets come from github.com/dhwaj1108/WinMac (3e379f9, for the
//! same build); there only the 30 fps cap is marked tested, so every other field is a lead to measure,
//! not a known setting.
//!
//! - `WINMAC_GRAPHICS_PRESET=inspect|cap|shadows|low|ultralow`: `inspect` writes nothing and logs the
//!   title's own values once; the others write the fork's preset (each includes the ones before it).
//! - `WINMAC_GRAPHICS_SET=name=value,...`: single fields by name (see [`FIELDS`]), written after the preset.
//!   This is the way to measure one setting at a time.
//!
//! Neither switch set: no hook is placed.

/// Size of the settings block `frame_settings_mgr_apply` takes.
pub const BLOCK_LEN: usize = 0x6F8;

/// How a field is stored.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    I32,
    U32,
    F32,
    Bool,
}

/// A value for a field.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Value {
    I32(i32),
    U32(u32),
    F32(f32),
    Bool(bool),
}

/// A named field of the block.
#[derive(Debug, Clone, Copy)]
pub struct Field {
    pub name: &'static str,
    pub offset: usize,
    pub kind: Kind,
}

const fn f(name: &'static str, offset: usize, kind: Kind) -> Field {
    Field { name, offset, kind }
}

/// Every field the fork names.
pub const FIELDS: &[Field] = &[
    f("frame_rate", 0x660, Kind::U32),
    f("motion_blur", 0x56C, Kind::Bool),
    f("dir_shadows", 0x4a0, Kind::I32),
    f("local_shadows", 0x4b8, Kind::I32),
    f("dir_ss_shadows", 0x50c, Kind::F32),
    f("rt_directional_shadows", 0x588, Kind::I32),
    f("rt_local_shadows", 0x58c, Kind::I32),
    f("rt_lod_light_shadows", 0x590, Kind::Bool),
    f("rt_dynamic_shadows", 0x591, Kind::Bool),
    f("shadow_alpha", 0x59c, Kind::I32),
    f("shadow_grass_shadows", 0x5a4, Kind::I32),
    f("shadow_long_shadows", 0x5a8, Kind::Bool),
    f("shadow_particle_shadows", 0x5a9, Kind::Bool),
    f("shadow_soft_shadows", 0x5ac, Kind::I32),
    f("height_shadows", 0x614, Kind::F32),
    f("gi", 0x4a8, Kind::I32),
    f("lighting_quality", 0x4b4, Kind::I32),
    f("mirror_quality", 0x4bc, Kind::I32),
    f("particles", 0x4c0, Kind::I32),
    f("reflections", 0x4c4, Kind::I32),
    f("tessellation", 0x4d0, Kind::I32),
    f("volumetrics", 0x4d8, Kind::I32),
    f("water_quality", 0x4dc, Kind::I32),
    f("alpha_transmission", 0x4f4, Kind::I32),
    f("decal_quality", 0x500, Kind::I32),
    f("deepsurface_quality", 0x508, Kind::I32),
    f("grass_lod", 0x518, Kind::F32),
    f("hair_gpu_memory_budget", 0x51c, Kind::I32),
    f("hair_simulation_quality", 0x520, Kind::I32),
    f("detail_dist", 0x524, Kind::F32),
    f("texture_distance_all", 0x528, Kind::F32),
    f("small_cull", 0x55c, Kind::F32),
    f("texture_streaming_quality", 0x564, Kind::I32),
    f("pom", 0x584, Kind::I32),
    f("sharpen", 0x5b4, Kind::F32),
    f("ssro_samples", 0x5b8, Kind::I32),
    f("tree_quality", 0x5c8, Kind::I32),
    f("tree_tessellation_enabled", 0x5cc, Kind::Bool),
    f("imposter_quality", 0x5d0, Kind::I32),
    f("vehicle_hd_count", 0x5dc, Kind::I32),
    f("vol_lighting", 0x5e0, Kind::I32),
    f("vol_unclamped", 0x5e8, Kind::Bool),
    f("water_lighting", 0x5ec, Kind::I32),
    f("water_reflection_res_x", 0x5f0, Kind::I32),
    f("water_reflection_res_y", 0x5f4, Kind::I32),
    f("water_ssr", 0x5f8, Kind::Bool),
    f("water_sim", 0x604, Kind::I32),
    f("water_wave_sim", 0x608, Kind::I32),
    f("water_tess", 0x60c, Kind::I32),
    f("timecycle_quality", 0x61c, Kind::I32),
];

/// The field named `name`.
pub fn field(name: &str) -> Option<Field> {
    FIELDS.iter().copied().find(|f| f.name.eq_ignore_ascii_case(name))
}

/// The fork's presets, each including the ones before it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Preset {
    Inspect,
    Cap,
    Shadows,
    Low,
    UltraLow,
}

impl Preset {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "inspect" => Some(Self::Inspect),
            "cap" => Some(Self::Cap),
            "shadows" => Some(Self::Shadows),
            "low" => Some(Self::Low),
            "ultralow" | "lowest" => Some(Self::UltraLow),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Inspect => "inspect",
            Self::Cap => "cap",
            Self::Shadows => "shadows",
            Self::Low => "low",
            Self::UltraLow => "ultralow",
        }
    }

    /// The writes of the preset, in order (a later write of the same field wins).
    pub fn writes(self) -> Vec<(&'static str, Value)> {
        use Value::*;
        let cap: &[(&str, Value)] = &[("frame_rate", U32(30)), ("motion_blur", Bool(false))];
        let shadows: &[(&str, Value)] = &[
            ("dir_shadows", I32(0)),
            ("local_shadows", I32(0)),
            ("dir_ss_shadows", F32(0.0)),
            ("rt_directional_shadows", I32(0)),
            ("rt_local_shadows", I32(0)),
            ("rt_lod_light_shadows", Bool(false)),
            ("rt_dynamic_shadows", Bool(false)),
            ("shadow_alpha", I32(0)),
            ("shadow_soft_shadows", I32(0)),
            ("shadow_grass_shadows", I32(0)),
            ("shadow_long_shadows", Bool(false)),
            ("shadow_particle_shadows", Bool(false)),
            ("height_shadows", F32(0.0)),
        ];
        let low: &[(&str, Value)] = &[
            ("gi", I32(0)),
            ("lighting_quality", I32(0)),
            ("mirror_quality", I32(0)),
            ("reflections", I32(0)),
            ("volumetrics", I32(0)),
            ("water_quality", I32(0)),
            ("alpha_transmission", I32(0)),
            ("decal_quality", I32(0)),
            ("deepsurface_quality", I32(0)),
            ("hair_gpu_memory_budget", I32(0)),
            ("hair_simulation_quality", I32(0)),
            ("texture_distance_all", F32(1.0)),
            ("texture_streaming_quality", I32(0)),
            ("vol_lighting", I32(0)),
            ("vol_unclamped", Bool(false)),
            ("sharpen", F32(0.75)),
            ("ssro_samples", I32(1)),
            ("tree_quality", I32(0)),
            ("tree_tessellation_enabled", Bool(false)),
            ("imposter_quality", I32(0)),
            ("vehicle_hd_count", I32(0)),
            ("water_reflection_res_x", I32(256)),
            ("water_reflection_res_y", I32(128)),
            ("water_ssr", Bool(false)),
            ("water_lighting", I32(0)),
            ("water_sim", I32(0)),
            ("water_wave_sim", I32(0)),
            ("water_tess", I32(0)),
            ("timecycle_quality", I32(0)),
            ("tessellation", I32(0)),
            ("pom", I32(0)),
            ("particles", I32(0)),
            ("grass_lod", F32(0.5)),
            ("detail_dist", F32(0.75)),
        ];
        let ultralow: &[(&str, Value)] = &[("grass_lod", F32(0.25)), ("detail_dist", F32(0.5)), ("small_cull", F32(2.0))];
        let parts: &[&[(&str, Value)]] = match self {
            Self::Inspect => &[],
            Self::Cap => &[cap],
            Self::Shadows => &[cap, shadows],
            Self::Low => &[cap, shadows, low],
            Self::UltraLow => &[cap, shadows, low, ultralow],
        };
        parts.iter().flat_map(|p| p.iter().copied()).collect()
    }
}

/// Parses `name=value` for a field, the value read as the field's kind (`true`/`false`/`1`/`0` for a flag).
fn parse_one(item: &str) -> Result<(&'static str, Value), String> {
    let (name, value) = item.split_once('=').ok_or_else(|| format!("{item:?}: no '='"))?;
    let fld = field(name.trim()).ok_or_else(|| format!("{:?}: no such field", name.trim()))?;
    let v = value.trim();
    let bad = || format!("{}: {v:?} is not a {:?}", fld.name, fld.kind);
    let value = match fld.kind {
        Kind::I32 => Value::I32(v.parse().map_err(|_| bad())?),
        Kind::U32 => Value::U32(v.parse().map_err(|_| bad())?),
        Kind::F32 => Value::F32(v.parse::<f32>().ok().filter(|x| x.is_finite()).ok_or_else(bad)?),
        Kind::Bool => Value::Bool(match v.to_ascii_lowercase().as_str() {
            "1" | "true" | "on" => true,
            "0" | "false" | "off" => false,
            _ => return Err(bad()),
        }),
    };
    Ok((fld.name, value))
}

/// Parses `WINMAC_GRAPHICS_SET`: the writes, and a message for each item not understood (left out).
pub fn parse_set(raw: &str) -> (Vec<(&'static str, Value)>, Vec<String>) {
    let (mut ok, mut bad) = (Vec::new(), Vec::new());
    for item in raw.split(',').map(str::trim).filter(|i| !i.is_empty()) {
        match parse_one(item) {
            Ok(w) => ok.push(w),
            Err(e) => bad.push(e),
        }
    }
    (ok, bad)
}

/// Writes `writes` into `block`; returns how many were written (a field outside the block is skipped).
pub fn apply(block: &mut [u8], writes: &[(&'static str, Value)]) -> usize {
    let mut n = 0;
    for &(name, value) in writes {
        let Some(fld) = field(name) else { continue };
        let width = if fld.kind == Kind::Bool { 1 } else { 4 };
        if fld.offset + width > block.len() {
            continue;
        }
        let at = &mut block[fld.offset..fld.offset + width];
        match value {
            Value::Bool(v) => at[0] = u8::from(v),
            Value::I32(v) => at.copy_from_slice(&v.to_le_bytes()),
            Value::U32(v) => at.copy_from_slice(&v.to_le_bytes()),
            Value::F32(v) => at.copy_from_slice(&v.to_le_bytes()),
        }
        n += 1;
    }
    n
}

/// Every field's value in `block`, `name=value` separated by spaces (to log the title's own settings).
pub fn describe(block: &[u8]) -> String {
    let word = |o: usize| block.get(o..o + 4).map(|b| <[u8; 4]>::try_from(b).unwrap());
    FIELDS
        .iter()
        .map(|fld| {
            let v = match fld.kind {
                Kind::Bool => block.get(fld.offset).map(|b| b.to_string()),
                Kind::I32 => word(fld.offset).map(|b| i32::from_le_bytes(b).to_string()),
                Kind::U32 => word(fld.offset).map(|b| u32::from_le_bytes(b).to_string()),
                Kind::F32 => word(fld.offset).map(|b| format!("{:.2}", f32::from_le_bytes(b))),
            };
            format!("{}={}", fld.name, v.unwrap_or_else(|| "?".into()))
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_field_lies_in_the_block_and_names_are_unique() {
        for (i, a) in FIELDS.iter().enumerate() {
            let width = if a.kind == Kind::Bool { 1 } else { 4 };
            assert!(a.offset + width <= BLOCK_LEN, "{}", a.name);
            assert!(FIELDS[i + 1..].iter().all(|b| b.name != a.name), "{} twice", a.name);
        }
        for p in [Preset::Cap, Preset::Shadows, Preset::Low, Preset::UltraLow] {
            assert!(p.writes().iter().all(|(n, _)| field(n).is_some()), "{}", p.as_str());
        }
    }

    #[test]
    fn presets_write_the_forks_fields() {
        let mut block = [0u8; BLOCK_LEN];
        assert_eq!(apply(&mut block, &Preset::Inspect.writes()), 0);
        assert_eq!(apply(&mut block, &Preset::Cap.writes()), 2);
        assert_eq!(u32::from_le_bytes(block[0x660..0x664].try_into().unwrap()), 30);
        apply(&mut block, &Preset::UltraLow.writes());
        assert_eq!(f32::from_le_bytes(block[0x518..0x51c].try_into().unwrap()), 0.25);
        assert_eq!(i32::from_le_bytes(block[0x5b8..0x5bc].try_into().unwrap()), 1);
        assert!(describe(&block).contains("frame_rate=30"));
    }

    #[test]
    fn single_fields_are_set_by_name() {
        let (w, bad) = parse_set("rt_local_shadows=0, volumetrics=1,water_ssr=off, grass_lod=0.5, nope=1, gi=x");
        assert_eq!(w.len(), 4);
        assert_eq!(bad.len(), 2);
        let mut block = [0xFFu8; BLOCK_LEN];
        assert_eq!(apply(&mut block, &w), 4);
        assert_eq!(i32::from_le_bytes(block[0x58c..0x590].try_into().unwrap()), 0);
        assert_eq!(i32::from_le_bytes(block[0x4d8..0x4dc].try_into().unwrap()), 1);
        assert_eq!(block[0x5f8], 0);
        assert_eq!(f32::from_le_bytes(block[0x518..0x51c].try_into().unwrap()), 0.5);
        assert!(parse_set("").0.is_empty());
    }
}
