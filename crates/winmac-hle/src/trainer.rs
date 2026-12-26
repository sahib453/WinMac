//! Shared state and Mod Menu actions for WinMac's built-in trainer
//! (`apps/winmac/src/trainer.rs`), opt-in with `WINMAC_TRAINER=1`.
//!
//! Driven by the in-game **Mod Menu** (`F4`, or `[Mods]` / `[NPCs]` / `[Clothes]`
//! inside the `F10` Settings overlay) and consumed on the game's script thread
//! each frame: God Mode, character/NPC switching, and modular wardrobe editing.

use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU32, Ordering};
use std::sync::{Mutex, OnceLock};

/// Category filter for the in-game `[NPCs]` character & wildlife browser.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum NpcCategory {
    PlayersStory = 0,
    Civilians = 1,
    Animals = 2,
    Birds = 3,
    Fish = 4,
    Logged = 5,
    Cutscene = 6,
    All = 7,
}

impl NpcCategory {
    pub const ALL: [Self; 8] = [
        Self::PlayersStory,
        Self::Civilians,
        Self::Animals,
        Self::Birds,
        Self::Fish,
        Self::Logged,
        Self::Cutscene,
        Self::All,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Self::PlayersStory => "Story & Players",
            Self::Civilians => "Civilians & Police",
            Self::Animals => "Animals & Reptiles",
            Self::Birds => "Birds",
            Self::Fish => "Fish & Sharks",
            Self::Logged => "Logged Nearby",
            Self::Cutscene => "Cutscene Rigs (Exp)",
            Self::All => "All Characters",
        }
    }

    pub fn badge(self) -> &'static str {
        match self {
            Self::PlayersStory => "player",
            Self::Civilians => "npc",
            Self::Animals => "animal",
            Self::Birds => "bird",
            Self::Fish => "fish",
            Self::Logged => "nearby",
            Self::Cutscene => "cutscn",
            Self::All => "ped",
        }
    }
}

/// One selectable in-game character, animal, or NPC model in the `[NPCs]` browser.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NpcRosterEntry {
    pub model: u64,
    pub raw_name: String,
    pub display_name: String,
    pub category: NpcCategory,
    pub logged_nearby: bool,
}

/// Category filter for the in-game `[Clothes]` modular wardrobe editor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum ClothingCategory {
    QuickActions = 0,
    Tops = 1,
    Shirts = 2,
    Jackets = 3,
    Hoodies = 4,
    Pants = 5,
    Shorts = 6,
    Skirts = 7,
    Dresses = 8,
    Swimwear = 9,
    Shoes = 10,
    Hats = 11,
    Eyewear = 12,
    Masks = 13,
    Armor = 14,
    Accessories = 15,
    All = 16,
}

impl ClothingCategory {
    pub const ALL: [Self; 17] = [
        Self::QuickActions,
        Self::Tops,
        Self::Shirts,
        Self::Jackets,
        Self::Hoodies,
        Self::Pants,
        Self::Shorts,
        Self::Skirts,
        Self::Dresses,
        Self::Swimwear,
        Self::Shoes,
        Self::Hats,
        Self::Eyewear,
        Self::Masks,
        Self::Armor,
        Self::Accessories,
        Self::All,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Self::QuickActions => "Quick Actions & Remove",
            Self::Tops => "Tops & T-Shirts",
            Self::Shirts => "Shirts & Polos",
            Self::Jackets => "Jackets & Coats",
            Self::Hoodies => "Hoodies & Sweats",
            Self::Pants => "Pants & Jeans",
            Self::Shorts => "Shorts",
            Self::Skirts => "Skirts",
            Self::Dresses => "Dresses & Full",
            Self::Swimwear => "Swimwear",
            Self::Shoes => "Shoes & Footwear",
            Self::Hats => "Hats & Helmets",
            Self::Eyewear => "Glasses & Shades",
            Self::Masks => "Masks & Bandanas",
            Self::Armor => "Armor & Gear",
            Self::Accessories => "Jewelry & Accs",
            Self::All => "All Clothing",
        }
    }

    pub fn badge(self) -> &'static str {
        match self {
            Self::QuickActions => "action",
            Self::Tops => "top",
            Self::Shirts => "shirt",
            Self::Jackets => "jacket",
            Self::Hoodies => "hoodie",
            Self::Pants => "pants",
            Self::Shorts => "shorts",
            Self::Skirts => "skirt",
            Self::Dresses => "dress",
            Self::Swimwear => "swim",
            Self::Shoes => "shoes",
            Self::Hats => "hat",
            Self::Eyewear => "shades",
            Self::Masks => "mask",
            Self::Armor => "armor",
            Self::Accessories => "acc",
            Self::All => "item",
        }
    }

    pub fn from_slot(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "tops" => Self::Tops,
            "shirts" => Self::Shirts,
            "jackets" => Self::Jackets,
            "hoodies" => Self::Hoodies,
            "pants" => Self::Pants,
            "shorts" => Self::Shorts,
            "skirts" => Self::Skirts,
            "dresses" => Self::Dresses,
            "swimwear" => Self::Swimwear,
            "shoes" => Self::Shoes,
            "hats" => Self::Hats,
            "eyewear" => Self::Eyewear,
            "masks" => Self::Masks,
            "armor" => Self::Armor,
            _ => Self::Accessories,
        }
    }
}

/// Which body rig's garments to show in `[Clothes]`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum ClothingRigFilter {
    Auto = 0,
    Male = 1,
    Female = 2,
    All = 3,
}

impl ClothingRigFilter {
    pub const ALL: [Self; 4] = [Self::Auto, Self::Male, Self::Female, Self::All];

    pub fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Male,
            2 => Self::Female,
            3 => Self::All,
            _ => Self::Auto,
        }
    }

    pub fn label(self, detected: char) -> &'static str {
        match self {
            Self::Auto => match detected {
                'M' => "Auto (Male rig)",
                'F' => "Auto (Female rig)",
                _ => "Auto (All rigs)",
            },
            Self::Male => "Male rig (MR1)",
            Self::Female => "Female rig (FR1)",
            Self::All => "All rigs (M + F)",
        }
    }
}

/// One modular garment discovered in `<exe_dir>/clothing_items.tsv`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClothingEntry {
    pub hash: u32,
    pub tag: u32,
    pub rig: char,
    pub category: ClothingCategory,
    pub display_name: String,
    pub raw_name: String,
}

/// One-shot modular wardrobe edit queued from `[Clothes]` to the game script thread.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ClothingRequest {
    EquipItem {
        hash: u32,
        tag: u32,
        category: ClothingCategory,
        name: String,
    },
    RemoveSlot {
        tags: Vec<u32>,
        label: String,
    },
    ResetBaseOutfit,
    CopyNearbyNpcOutfit,
    RandomOutfit {
        items: Vec<u32>,
    },
}

/// One-shot character/NPC actions triggered from the Mod Menu.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModAction {
    SwitchNearbyNpc,
    RestoreOriginalNpc,
    ScanNpcCatalog,
}

static GOD: AtomicBool = AtomicBool::new(false);
static NPC_STATUS: Mutex<String> = Mutex::new(String::new());
static NPC_CATALOG_COUNT: AtomicU32 = AtomicU32::new(0);
static PENDING_NPC_MODEL: Mutex<Option<(u64, String)>> = Mutex::new(None);
static WARDROBE_STATUS: Mutex<String> = Mutex::new(String::new());
static PLAYER_RIG: AtomicU8 = AtomicU8::new(b'A');
static CLOTHING_RIG_FILTER: AtomicU8 = AtomicU8::new(ClothingRigFilter::Auto as u8);
static PENDING_CLOTHING: Mutex<Vec<ClothingRequest>> = Mutex::new(Vec::new());
static PENDING_ACTIONS: Mutex<Vec<ModAction>> = Mutex::new(Vec::new());

/// Whether `WINMAC_TRAINER=1` turned the trainer & Mod Menu on for this run.
pub fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("WINMAC_TRAINER").is_ok_and(|v| matches!(v.trim(), "1" | "on" | "true"))
    })
}

/// Toggles god mode and returns the new state.
pub fn toggle_god() -> bool {
    !GOD.fetch_xor(true, Ordering::AcqRel)
}

/// Whether god mode is on.
pub fn god() -> bool {
    GOD.load(Ordering::Acquire)
}

/// Sets the active NPC switcher status text shown in the Mod Menu.
pub fn set_npc_status(status: &str) {
    if let Ok(mut s) = NPC_STATUS.lock() {
        s.clear();
        s.push_str(status);
    }
}

/// Returns the active NPC switcher status text (defaults to `"Original Character"`).
pub fn npc_status() -> String {
    NPC_STATUS
        .lock()
        .ok()
        .filter(|s| !s.is_empty())
        .map_or_else(|| "Original Character".to_owned(), |s| s.clone())
}

/// Records how many unique NPC models have been logged in `npc_catalog.csv`.
pub fn set_npc_catalog_count(count: u32) {
    NPC_CATALOG_COUNT.store(count, Ordering::Release);
}

/// Returns how many unique NPC models have been logged in `npc_catalog.csv`.
pub fn npc_catalog_count() -> u32 {
    NPC_CATALOG_COUNT.load(Ordering::Acquire)
}

/// Queues switching player control into a specific ped model hash from `[NPCs]`.
pub fn request_npc_model(model: u64, display_name: String) {
    if let Ok(mut slot) = PENDING_NPC_MODEL.lock() {
        *slot = Some((model, display_name));
    }
}

/// Takes a queued ped model switch request, if any.
pub fn take_npc_model() -> Option<(u64, String)> {
    PENDING_NPC_MODEL.lock().ok().and_then(|mut s| s.take())
}

/// Updates the short status string displayed in the `[Clothes]` tab.
pub fn set_wardrobe_status(status: &str) {
    if let Ok(mut s) = WARDROBE_STATUS.lock() {
        s.clear();
        s.push_str(status);
    }
}

/// Returns the last wardrobe status message.
pub fn wardrobe_status() -> String {
    WARDROBE_STATUS
        .lock()
        .ok()
        .filter(|s| !s.is_empty())
        .map_or_else(|| "Ready".to_owned(), |s| s.clone())
}

/// Sets the auto-detected player rig (`'M'`, `'F'`, or `'A'`).
pub fn set_player_rig(rig: char) {
    let b = match rig {
        'M' | 'm' => b'M',
        'F' | 'f' => b'F',
        _ => b'A',
    };
    PLAYER_RIG.store(b, Ordering::Release);
}

/// Returns the auto-detected player rig (`'M'`, `'F'`, or `'A'`).
pub fn player_rig() -> char {
    PLAYER_RIG.load(Ordering::Acquire) as char
}

pub fn clothing_rig_filter() -> ClothingRigFilter {
    ClothingRigFilter::from_u8(CLOTHING_RIG_FILTER.load(Ordering::Acquire))
}

pub fn set_clothing_rig_filter(filter: ClothingRigFilter) {
    CLOTHING_RIG_FILTER.store(filter as u8, Ordering::Release);
}

/// Queues a modular wardrobe edit to run on the game script thread.
pub fn request_clothing(req: ClothingRequest) {
    if let Ok(mut q) = PENDING_CLOTHING.lock()
        && q.len() < 16
    {
        q.push(req);
    }
}

/// Takes the next queued modular wardrobe edit, if any.
pub fn take_clothing() -> Option<ClothingRequest> {
    PENDING_CLOTHING
        .lock()
        .ok()
        .and_then(|mut q| if q.is_empty() { None } else { Some(q.remove(0)) })
}

/// Queues a one-shot action from the Mod Menu to run on the game script thread.
pub fn request_action(action: ModAction) {
    if let Ok(mut q) = PENDING_ACTIONS.lock()
        && q.len() < 16
    {
        q.push(action);
    }
}

/// Takes the next queued mod action, if any.
pub fn take_action() -> Option<ModAction> {
    PENDING_ACTIONS
        .lock()
        .ok()
        .and_then(|mut q| if q.is_empty() { None } else { Some(q.remove(0)) })
}

/// Loads modular clothing items from `<exe_dir>/clothing_items.tsv`.
pub fn discover_clothing_catalog() -> Vec<ClothingEntry> {
    let Some(dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)) else {
        return Vec::new();
    };
    discover_clothing_catalog_in(&dir)
}

pub fn discover_clothing_catalog_in(dir: &Path) -> Vec<ClothingEntry> {
    let path = dir.join("clothing_items.tsv");
    let Ok(text) = std::fs::read_to_string(&path) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with("slot\t") {
            continue;
        }
        let cols: Vec<&str> = trimmed.split('\t').collect();
        if cols.len() < 5 {
            continue;
        }
        let slot = ClothingCategory::from_slot(cols[0]);
        let rig = cols[1].trim().chars().next().unwrap_or('A').to_ascii_uppercase();
        let hex = cols[2].trim().trim_start_matches("0x").trim_start_matches("0X");
        let Ok(hash) = u32::from_str_radix(hex, 16) else {
            continue;
        };
        if hash == 0 {
            continue;
        }
        let tag_hex = cols[3].trim().trim_start_matches("0x").trim_start_matches("0X");
        let tag = u32::from_str_radix(tag_hex, 16).unwrap_or(0);
        let display_name = cols[4].trim();
        if display_name.is_empty() {
            continue;
        }
        let raw_name = cols.get(5).copied().unwrap_or(display_name).trim();
        out.push(ClothingEntry {
            hash,
            tag,
            rig,
            category: slot,
            display_name: display_name.to_owned(),
            raw_name: raw_name.to_owned(),
        });
    }
    out
}

/// Loads selectable character, animal, and NPC models from `<exe_dir>/ped_roster.tsv`
/// (falling back to `ped_models.tsv` / `ped_hashes.tsv`) merged with any nearby models
/// logged in `npc_catalog.csv`.
pub fn discover_npc_roster() -> Vec<NpcRosterEntry> {
    let Some(dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)) else {
        return Vec::new();
    };
    discover_npc_roster_in(&dir)
}

pub fn discover_npc_roster_in(dir: &Path) -> Vec<NpcRosterEntry> {
    let mut entries: Vec<NpcRosterEntry> = Vec::new();
    for fname in ["ped_roster.tsv", "ped_models.tsv", "ped_hashes.tsv"] {
        let p = dir.join(fname);
        let Ok(text) = std::fs::read_to_string(&p) else {
            continue;
        };
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let parts: Vec<&str> = trimmed.split('\t').collect();
            if parts.len() < 2 {
                continue;
            }
            let hex = parts[0].trim().trim_start_matches("0x").trim_start_matches("0X");
            let Ok(model) = u64::from_str_radix(hex, 16) else {
                continue;
            };
            if model == 0 || entries.iter().any(|e| e.model == model) {
                continue;
            }
            let raw = parts[1].trim();
            if raw.is_empty() {
                continue;
            }
            let raw_low = raw.to_ascii_lowercase();
            if raw_low == "contact"
                || raw_low.starts_with("csc_")
                || raw_low.starts_with("css_")
                || raw_low.starts_with("cut_")
                || raw_low.starts_with("contact_")
                || raw_low.starts_with("v_")
                || raw_low.starts_with("ci_")
                || raw_low.starts_with("cri_")
            {
                continue;
            }
            let category = classify_ped_model(raw);
            let display_name = pretty_ped_name(raw);
            entries.push(NpcRosterEntry {
                model,
                raw_name: raw.to_owned(),
                display_name,
                category,
                logged_nearby: false,
            });
        }
        if !entries.is_empty() {
            break;
        }
    }

    if let Ok(text) = std::fs::read_to_string(dir.join("npc_catalog.csv")) {
        for line in text.lines() {
            let s = line.trim();
            if s.is_empty() || s.starts_with('#') || s.starts_with("index,") {
                continue;
            }
            let cols: Vec<&str> = s.splitn(7, ',').collect();
            if cols.len() < 2 {
                continue;
            }
            let hex = cols[1].trim().trim_start_matches("0x").trim_start_matches("0X");
            let Ok(model) = u64::from_str_radix(hex, 16) else {
                continue;
            };
            let label = cols.get(6).copied().unwrap_or("").trim();
            if let Some(existing) = entries.iter_mut().find(|e| e.model == model) {
                existing.logged_nearby = true;
                if !label.is_empty() && !label.eq_ignore_ascii_case(&existing.raw_name) {
                    existing.display_name = label.to_owned();
                }
            } else {
                let idx = cols[0].trim();
                let display_name = if !label.is_empty() {
                    label.to_owned()
                } else {
                    format!("Logged NPC #{idx}")
                };
                entries.push(NpcRosterEntry {
                    model,
                    raw_name: format!("0x{model:016X}"),
                    display_name,
                    category: NpcCategory::Logged,
                    logged_nearby: true,
                });
            }
        }
    }

    entries.sort_by(|a, b| {
        (a.category as u8)
            .cmp(&(b.category as u8))
            .then_with(|| a.display_name.to_ascii_lowercase().cmp(&b.display_name.to_ascii_lowercase()))
    });
    entries
}

fn classify_ped_model(raw: &str) -> NpcCategory {
    let low = raw.to_ascii_lowercase();
    if low.starts_with("player_") || low.starts_with("ig_") || low.starts_with("ag_") {
        NpcCategory::PlayersStory
    } else if low.starts_with("cs_") || low.starts_with("css_") {
        NpcCategory::Cutscene
    } else if low.starts_with("crb_") {
        NpcCategory::Birds
    } else if low.starts_with("crf_") {
        NpcCategory::Fish
    } else if low.starts_with("crm_")
        || low.starts_with("crr_")
        || low.starts_with("cra_")
        || low.starts_with("crc_")
        || low.starts_with("a_c_")
    {
        NpcCategory::Animals
    } else {
        NpcCategory::Civilians
    }
}

/// Formats an internal ped model identifier into a concise, readable display title.
pub fn pretty_ped_name(raw: &str) -> String {
    let low = raw.to_ascii_lowercase();
    if low == "player_story000_00" {
        return "Story Protagonist 00".to_owned();
    }
    if low == "player_story000_01" {
        return "Story Protagonist 01".to_owned();
    }
    let mut s = raw.trim();
    for prefix in [
        "crm_", "crr_", "crb_", "crf_", "cra_", "crc_", "cri_", "css_", "cs_", "ig_", "a_f_x_aa_",
        "a_m_x_aa_", "a_f_o_", "a_m_o_", "a_f_m_", "a_m_m_", "a_f_y_", "a_m_y_", "s_f_m_",
        "s_m_m_", "s_f_y_", "s_m_y_", "g_f_y_", "g_m_y_", "g_m_m_", "ag_", "ex_", "m_",
    ] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest;
            break;
        }
    }
    let mut tokens: Vec<&str> = s.split('_').filter(|t| !t.is_empty()).collect();
    while tokens.len() > 2
        && matches!(tokens.last().copied(), Some("00" | "low" | "mid" | "high" | "mixed" | "casual"))
    {
        tokens.pop();
    }
    if tokens.len() > 2
        && matches!(tokens[tokens.len() - 2], "m" | "f")
        && tokens.last().is_some_and(|t| t.len() == 2 && t.chars().all(|c| c.is_ascii_digit()))
    {
        let sex = tokens[tokens.len() - 2];
        let num = tokens[tokens.len() - 1];
        tokens.truncate(tokens.len() - 2);
        if num != "00" {
            tokens.push(num);
        } else if sex == "f" && low.starts_with("crm_") {
            tokens.push("Female");
        }
    } else if tokens.len() > 1 && matches!(tokens.last().copied(), Some("m" | "f" | "00")) {
        tokens.pop();
    }
    let mut out = String::new();
    for (i, tok) in tokens.iter().enumerate() {
        if i > 0 {
            out.push(' ');
        }
        let mut chars = tok.chars();
        if let Some(first) = chars.next() {
            for up in first.to_uppercase() {
                out.push(up);
            }
            out.push_str(chars.as_str());
        }
    }
    if low.starts_with("a_f_") || low.starts_with("s_f_") || low.starts_with("g_f_") {
        out.push_str(" (F)");
    } else if low.starts_with("a_m_") || low.starts_with("s_m_") || low.starts_with("g_m_") {
        out.push_str(" (M)");
    }
    if out.is_empty() { raw.to_owned() } else { out }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trainer_toggles_and_queues_roundtrip() {
        let was_god = god();
        assert_eq!(toggle_god(), !was_god);
        assert_eq!(toggle_god(), was_god);

        request_action(ModAction::SwitchNearbyNpc);
        assert_eq!(take_action(), Some(ModAction::SwitchNearbyNpc));
        request_action(ModAction::RestoreOriginalNpc);
        assert_eq!(take_action(), Some(ModAction::RestoreOriginalNpc));
        assert_eq!(take_action(), None);

        set_npc_status("NPC #2 (0x12345678)");
        assert_eq!(npc_status(), "NPC #2 (0x12345678)");
        set_npc_status("");
        assert_eq!(npc_status(), "Original Character");

        request_npc_model(0x7850_6778_6233_950A, "Squirrel".into());
        assert_eq!(take_npc_model(), Some((0x7850_6778_6233_950A, "Squirrel".into())));
        assert_eq!(take_npc_model(), None);

        assert_eq!(pretty_ped_name("crr_alligator_twohead_m_00"), "Alligator Twohead");
        assert_eq!(pretty_ped_name("player_story000_01"), "Story Protagonist 01");
        assert_eq!(classify_ped_model("crf_shark_tiger_m_00"), NpcCategory::Fish);
        assert_eq!(classify_ped_model("crb_flamingo_american_m_00"), NpcCategory::Birds);
        assert_eq!(classify_ped_model("crm_panther_florida_m_00"), NpcCategory::Animals);

        request_clothing(ClothingRequest::ResetBaseOutfit);
        assert_eq!(take_clothing(), Some(ClothingRequest::ResetBaseOutfit));
        assert_eq!(take_clothing(), None);

        set_player_rig('F');
        assert_eq!(player_rig(), 'F');
        set_player_rig('A');

        set_wardrobe_status("Equipped Jacket");
        assert_eq!(wardrobe_status(), "Equipped Jacket");
        set_wardrobe_status("");
        assert_eq!(wardrobe_status(), "Ready");
    }
}
