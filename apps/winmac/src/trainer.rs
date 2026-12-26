//! Built-in mod menu & script trainer, opt-in with `WINMAC_TRAINER=1`:
//! opens with `F4` (or via the `[Mods]` / `[NPCs]` / `[Clothes]` tabs in the
//! `F10` Settings overlay) for God Mode, character/NPC switching, and live
//! modular clothing edits.
//!
//! Calls the title's script natives directly with no fibers by detouring the
//! `PLAYER_PED_ID` handler so the trainer ticks once per frame on the elected
//! game script thread before the original handler runs.
//!
//! - Natives are located in the mapped image via its exception directory:
//!   handlers begin with `cmp dword [rcx+10h], 0` and branch on sign to a cold
//!   block loading the 64-bit native id (`mov r64, imm64`).
//! - Each handler takes `{args, ret, argc, retc}` of 8-byte cells (an entity
//!   is two cells; a 3D vector is two cells of `f32` lanes `(x, y)` and `(z, w)`).
//!
//! Diagnostic messages are written to the WinMac log and to `trainer.log`
//! beside `winmac.exe`.

mod npc_switch;
mod wardrobe;

use std::io::Write as _;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

const PLAYER_PED_ID: u64 = 0x6471_F11F_F69D_8A77;
const GET_FRAME_COUNT: u64 = 0x030E_FF3E_8820_56A7;
const GET_ID_OF_THIS_THREAD: u64 = 0x9410_969F_AAAD_A3CB;
const DOES_ENTITY_EXIST: u64 = 0xD1F0_E988_2BD4_2914;
const SET_ENTITY_INVINCIBLE: u64 = 0x3BD9_0347_5A3C_78C9;
const SET_ENTITY_CAN_BE_DAMAGED: u64 = 0x46F1_79E0_F2F9_2ADD;
const GET_ENTITY_COORDS: u64 = 0x6C66_0BB2_5792_A0F9;
const GET_ENTITY_FORWARD_VECTOR: u64 = 0xA44F_6468_DBED_263F;
const IS_ENTITY_DEAD: u64 = 0x18AF_B445_82A4_E077;

const RESET_ENTITY_ALPHA: u64 = 0xB886_2654_8BB4_610B;
const GET_PLAYER_INDEX: u64 = 0x26A8_372B_B81C_7A4F;
const CHANGE_PLAYER_PED: u64 = 0x0AB7_68C9_0340_657C;
const SET_PLAYER_MODEL: u64 = 0x895C_EAF9_12BF_C7FF;
const GET_CLOSEST_PED: u64 = 0x5880_7E9B_3CC5_4789;
const CLEAR_PED_TASKS: u64 = 0xE950_0D32_1E10_C3ED;
const IS_PED_A_PLAYER: u64 = 0x7393_4974_EDAC_B3CB;
const IS_PED_DEAD_OR_DYING: u64 = 0x7736_AFC7_CCE8_2124;
const GET_ENTITY_MODEL: u64 = 0x6DEF_2C9A_2589_560C;
const IS_MODEL_VALID: u64 = 0xF848_F103_C6D3_7271;
const IS_MODEL_IN_CDIMAGE: u64 = 0x8E93_0071_290C_4928;
const IS_MODEL_A_PED: u64 = 0x292E_8225_3C0F_6216;
const REQUEST_MODEL: u64 = 0x9DB9_03CF_05D7_01C5;
const HAS_MODEL_LOADED: u64 = 0x622A_2E49_ED7C_4747;
const SET_MODEL_AS_NO_LONGER_NEEDED: u64 = 0xD742_B065_B526_9106;
const CREATE_PED: u64 = 0xC3A8_018F_37C8_3A00;

const REQUEST_OUTFIT_COLLECTION: u64 = 0xF3C8_7E2F_9F2F_F6B1;
const RELEASE_OUTFIT_COLLECTION: u64 = 0x8D7F_C247_5110_7432;
const COPY_APPEARANCE_TO_COLLECTION: u64 = 0xC4A6_6B60_B1AB_2291;
const COPY_PED_OUTFIT_TO_COLLECTION: u64 = 0xB50C_7619_AE6B_8700;
const COPY_PED_BASE_OUTFIT_TO_COLLECTION: u64 = 0x0190_5CE1_0F8F_2159;
const INSERT_OUTFIT_COLLECTION_ITEM: u64 = 0x7022_29C7_0178_11F7;
const REMOVE_OUTFIT_COLLECTION_ITEM: u64 = 0x0154_5934_1C6A_1F83;
const REMOVE_OUTFIT_ITEMS_WITH_TAG: u64 = 0xE046_A2B2_52AF_148F;
const FORCE_APPLY_OUTFIT_COLLECTION: u64 = 0x445E_49C5_5E96_BD9E;
const GET_KIT_CATEGORY: u64 = 0xDD88_0D8F_2B94_52E2;
const FINALIZE_APPEARANCE: u64 = 0x7CB2_C442_17AD_78A0;
const APPLY_APPEARANCE: u64 = 0xCB93_8A84_ADA7_AA53;

/// Required natives found by id when the trainer installs.
const WANTED: [(u64, &str); 9] = [
    (PLAYER_PED_ID, "PLAYER_PED_ID"),
    (GET_FRAME_COUNT, "GET_FRAME_COUNT"),
    (GET_ID_OF_THIS_THREAD, "GET_ID_OF_THIS_THREAD"),
    (DOES_ENTITY_EXIST, "DOES_ENTITY_EXIST"),
    (SET_ENTITY_INVINCIBLE, "SET_ENTITY_INVINCIBLE"),
    (SET_ENTITY_CAN_BE_DAMAGED, "SET_ENTITY_CAN_BE_DAMAGED"),
    (GET_ENTITY_COORDS, "GET_ENTITY_COORDS"),
    (GET_ENTITY_FORWARD_VECTOR, "GET_ENTITY_FORWARD_VECTOR"),
    (IS_ENTITY_DEAD, "IS_ENTITY_DEAD"),
];

/// Optional natives used when present (missing ones degrade cleanly without disabling the trainer).
const OPTIONAL: [(u64, &str); 28] = [
    (RESET_ENTITY_ALPHA, "RESET_ENTITY_ALPHA"),
    (GET_PLAYER_INDEX, "GET_PLAYER_INDEX"),
    (CHANGE_PLAYER_PED, "CHANGE_PLAYER_PED"),
    (SET_PLAYER_MODEL, "SET_PLAYER_MODEL"),
    (GET_CLOSEST_PED, "GET_CLOSEST_PED"),
    (CLEAR_PED_TASKS, "CLEAR_PED_TASKS"),
    (IS_PED_A_PLAYER, "IS_PED_A_PLAYER"),
    (IS_PED_DEAD_OR_DYING, "IS_PED_DEAD_OR_DYING"),
    (GET_ENTITY_MODEL, "GET_ENTITY_MODEL"),
    (IS_MODEL_VALID, "IS_MODEL_VALID"),
    (IS_MODEL_IN_CDIMAGE, "IS_MODEL_IN_CDIMAGE"),
    (IS_MODEL_A_PED, "IS_MODEL_A_PED"),
    (REQUEST_MODEL, "REQUEST_MODEL"),
    (HAS_MODEL_LOADED, "HAS_MODEL_LOADED"),
    (SET_MODEL_AS_NO_LONGER_NEEDED, "SET_MODEL_AS_NO_LONGER_NEEDED"),
    (CREATE_PED, "CREATE_PED"),
    (REQUEST_OUTFIT_COLLECTION, "REQUEST_OUTFIT_COLLECTION"),
    (RELEASE_OUTFIT_COLLECTION, "RELEASE_OUTFIT_COLLECTION"),
    (COPY_APPEARANCE_TO_COLLECTION, "COPY_APPEARANCE_TO_COLLECTION"),
    (COPY_PED_OUTFIT_TO_COLLECTION, "COPY_PED_OUTFIT_TO_COLLECTION"),
    (COPY_PED_BASE_OUTFIT_TO_COLLECTION, "COPY_PED_BASE_OUTFIT_TO_COLLECTION"),
    (INSERT_OUTFIT_COLLECTION_ITEM, "INSERT_OUTFIT_COLLECTION_ITEM"),
    (REMOVE_OUTFIT_COLLECTION_ITEM, "REMOVE_OUTFIT_COLLECTION_ITEM"),
    (REMOVE_OUTFIT_ITEMS_WITH_TAG, "REMOVE_OUTFIT_ITEMS_WITH_TAG"),
    (FORCE_APPLY_OUTFIT_COLLECTION, "FORCE_APPLY_OUTFIT_COLLECTION"),
    (GET_KIT_CATEGORY, "GET_KIT_CATEGORY"),
    (FINALIZE_APPEARANCE, "FINALIZE_APPEARANCE"),
    (APPLY_APPEARANCE, "APPLY_APPEARANCE"),
];

/// `PLAYER_PED_ID`'s entry bytes on the supported build: `push rsi; push rdi; push rbx; sub rsp, 0x30`.
const PLAYER_PED_ID_ENTRY: [u8; 7] = [0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x30];

const ELECT_FRAMES: i64 = 60;
const LOST_FRAMES: i64 = 90;
/// God mode is re-asserted periodically because title scripts can clear invincibility.
const GOD_EVERY: i64 = 30;

#[repr(C)]
struct NativeContext {
    args: *mut u64,
    ret: *mut u64,
    argc: i32,
    retc: i32,
}

#[repr(C, align(16))]
struct Cells([u64; 32]);

type Handler = unsafe extern "C" fn(*mut NativeContext);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Entity(u64, u64);

#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Vec3 {
    x: f32,
    y: f32,
    z: f32,
}

impl Vec3 {
    fn from_cells(a: u64, b: u64) -> Self {
        Self {
            x: f32::from_bits(a as u32),
            y: f32::from_bits((a >> 32) as u32),
            z: f32::from_bits(b as u32),
        }
    }

    fn cells(self) -> [u64; 2] {
        [
            u64::from(self.x.to_bits()) | (u64::from(self.y.to_bits()) << 32),
            u64::from(self.z.to_bits()),
        ]
    }
}

/// Resolved native addresses fixed for the lifetime of the process.
struct Bound {
    base: usize,
    size: usize,
    natives: [usize; WANTED.len()],
    reset_entity_alpha: usize,
    get_player_index: usize,
    change_player_ped: usize,
    set_player_model: usize,
    get_closest_ped: usize,
    clear_ped_tasks: usize,
    is_ped_a_player: usize,
    is_ped_dead_or_dying: usize,
    get_entity_model: usize,
    is_model_valid: usize,
    is_model_in_cdimage: usize,
    is_model_a_ped: usize,
    request_model: usize,
    has_model_loaded: usize,
    set_model_no_longer_needed: usize,
    create_ped: usize,
    request_outfit_collection: usize,
    release_outfit_collection: usize,
    copy_appearance_to_collection: usize,
    copy_ped_outfit_to_collection: usize,
    copy_ped_base_outfit_to_collection: usize,
    insert_outfit_collection_item: usize,
    remove_outfit_collection_item: usize,
    remove_outfit_items_with_tag: usize,
    force_apply_outfit_collection: usize,
    get_kit_category: usize,
    finalize_appearance: usize,
    apply_appearance: usize,
}

static BOUND: std::sync::OnceLock<Bound> = std::sync::OnceLock::new();
static ORIGINAL: AtomicUsize = AtomicUsize::new(0);
static TICKING: AtomicBool = AtomicBool::new(false);
static STATE: Mutex<State> = Mutex::new(State::new());

struct Seen {
    id: i64,
    frames: i64,
    last: i64,
}

struct State {
    chosen: i64,
    chosen_seen: i64,
    elect_start: i64,
    seen: Vec<Seen>,
    last_frame: i64,
    god_on: bool,
    god_at: i64,
    npc: npc_switch::NpcSwitcher,
    wardrobe: wardrobe::WardrobeCtrl,
    said_ready: bool,
}

impl State {
    const fn new() -> Self {
        Self {
            chosen: -1,
            chosen_seen: 0,
            elect_start: -1,
            seen: Vec::new(),
            last_frame: i64::MIN,
            god_on: false,
            god_at: 0,
            npc: npc_switch::NpcSwitcher::new(),
            wardrobe: wardrobe::WardrobeCtrl::new(),
            said_ready: false,
        }
    }

    /// Elects the script thread that calls `PLAYER_PED_ID` on the most of 60 frames,
    /// re-electing if that thread goes quiet for 90 frames.
    fn elected(&mut self, frame: i64, thread: i64) -> bool {
        if self.chosen >= 0 {
            if thread == self.chosen {
                self.chosen_seen = frame;
                return true;
            }
            if frame - self.chosen_seen < LOST_FRAMES {
                return false;
            }
            say(&format!("game script thread {} stopped: electing another", self.chosen));
            self.chosen = -1;
            self.elect_start = -1;
        }
        if self.elect_start < 0 {
            self.elect_start = frame;
            self.seen.clear();
        }
        match self.seen.iter_mut().find(|s| s.id == thread) {
            None => self.seen.push(Seen { id: thread, frames: 1, last: frame }),
            Some(s) if s.last != frame => {
                s.frames += 1;
                s.last = frame;
            }
            Some(_) => {}
        }
        if frame - self.elect_start < ELECT_FRAMES {
            return false;
        }
        let Some(best) = self.seen.iter().max_by(|a, b| a.frames.cmp(&b.frames).then(b.id.cmp(&a.id))) else {
            return false;
        };
        self.chosen = best.id;
        self.chosen_seen = frame;
        say(&format!(
            "ticking in game script thread {} (calls on {} of {} frames, {} threads seen)",
            best.id,
            best.frames,
            frame - self.elect_start,
            self.seen.len()
        ));
        self.chosen == thread
    }
}

/// Writes a line to the WinMac log and to `trainer.log` beside `winmac.exe`
/// (rotating the previous session's log to `trainer.prev.log`).
fn say(line: &str) {
    tracing::info!("trainer: {line}");
    static FILE: std::sync::OnceLock<Option<Mutex<std::fs::File>>> = std::sync::OnceLock::new();
    let file = FILE.get_or_init(|| {
        let path = std::env::current_exe().ok()?.with_file_name("trainer.log");
        let prev = path.with_file_name("trainer.prev.log");
        let _ = std::fs::copy(&path, &prev);
        std::fs::File::create(path).ok().map(Mutex::new)
    });
    if let Some(file) = file
        && let Ok(mut f) = file.lock()
    {
        let _ = writeln!(f, "{line}");
        let _ = f.flush();
    }
}

/// Finds native handlers in the mapped image at `base` and detours `PLAYER_PED_ID`.
/// Does nothing unless `WINMAC_TRAINER=1`.
pub fn install(base: usize, size: usize) {
    if !winmac_hle::trainer::enabled() {
        return;
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        let _ = (base, size);
        say("off: x86-64 builds only");
    }
    #[cfg(target_arch = "x86_64")]
    install_x86_64(base, size);
}

#[cfg(target_arch = "x86_64")]
fn install_x86_64(base: usize, size: usize) {
    // SAFETY: the title's image is mapped at `base` for `size` bytes and no title thread runs yet.
    let Some(text) = (unsafe { text_section(base, size) }) else {
        say("off: no .text section in the title's image");
        return;
    };
    // SAFETY: as above.
    let found = unsafe { scan_natives(base, size, text) };
    let mut natives = [0usize; WANTED.len()];
    let mut missing = Vec::new();
    for (i, (id, name)) in WANTED.iter().enumerate() {
        match found.iter().find(|(f, _)| f == id) {
            Some(&(_, at)) if at != 0 => natives[i] = at,
            _ => missing.push(*name),
        }
    }
    if !missing.is_empty() {
        say(&format!("off: natives not found in this build: {}", missing.join(", ")));
        return;
    }
    let player_ped_id = natives[0];
    // SAFETY: inside the mapped image.
    if unsafe { std::slice::from_raw_parts(player_ped_id as *const u8, PLAYER_PED_ID_ENTRY.len()) }
        != PLAYER_PED_ID_ENTRY
    {
        say(&format!(
            "off: PLAYER_PED_ID at title+{:#x} starts with other code than the supported build's",
            player_ped_id - base
        ));
        return;
    }
    let opt_at = |id: u64| found.iter().find(|(f, _)| *f == id).map_or(0, |&(_, at)| at);
    let reset_entity_alpha = opt_at(RESET_ENTITY_ALPHA);
    let get_player_index = opt_at(GET_PLAYER_INDEX);
    let change_player_ped = opt_at(CHANGE_PLAYER_PED);
    let set_player_model = opt_at(SET_PLAYER_MODEL);
    let get_closest_ped = opt_at(GET_CLOSEST_PED);
    let clear_ped_tasks = opt_at(CLEAR_PED_TASKS);
    let is_ped_a_player = opt_at(IS_PED_A_PLAYER);
    let is_ped_dead_or_dying = opt_at(IS_PED_DEAD_OR_DYING);
    let get_entity_model = opt_at(GET_ENTITY_MODEL);
    let is_model_valid = opt_at(IS_MODEL_VALID);
    let is_model_in_cdimage = opt_at(IS_MODEL_IN_CDIMAGE);
    let is_model_a_ped = opt_at(IS_MODEL_A_PED);
    let request_model = opt_at(REQUEST_MODEL);
    let has_model_loaded = opt_at(HAS_MODEL_LOADED);
    let set_model_no_longer_needed = opt_at(SET_MODEL_AS_NO_LONGER_NEEDED);
    let create_ped = opt_at(CREATE_PED);
    let request_outfit_collection = opt_at(REQUEST_OUTFIT_COLLECTION);
    let release_outfit_collection = opt_at(RELEASE_OUTFIT_COLLECTION);
    let copy_appearance_to_collection = opt_at(COPY_APPEARANCE_TO_COLLECTION);
    let copy_ped_outfit_to_collection = opt_at(COPY_PED_OUTFIT_TO_COLLECTION);
    let copy_ped_base_outfit_to_collection = opt_at(COPY_PED_BASE_OUTFIT_TO_COLLECTION);
    let insert_outfit_collection_item = opt_at(INSERT_OUTFIT_COLLECTION_ITEM);
    let remove_outfit_collection_item = opt_at(REMOVE_OUTFIT_COLLECTION_ITEM);
    let remove_outfit_items_with_tag = opt_at(REMOVE_OUTFIT_ITEMS_WITH_TAG);
    let force_apply_outfit_collection = opt_at(FORCE_APPLY_OUTFIT_COLLECTION);
    let get_kit_category = opt_at(GET_KIT_CATEGORY);
    let finalize_appearance = opt_at(FINALIZE_APPEARANCE);
    let apply_appearance = opt_at(APPLY_APPEARANCE);
    let wardrobe_ok = request_outfit_collection != 0
        && insert_outfit_collection_item != 0
        && finalize_appearance != 0
        && apply_appearance != 0;
    if BOUND
        .set(Bound {
            base,
            size,
            natives,
            reset_entity_alpha,
            get_player_index,
            change_player_ped,
            set_player_model,
            get_closest_ped,
            clear_ped_tasks,
            is_ped_a_player,
            is_ped_dead_or_dying,
            get_entity_model,
            is_model_valid,
            is_model_in_cdimage,
            is_model_a_ped,
            request_model,
            has_model_loaded,
            set_model_no_longer_needed,
            create_ped,
            request_outfit_collection,
            release_outfit_collection,
            copy_appearance_to_collection,
            copy_ped_outfit_to_collection,
            copy_ped_base_outfit_to_collection,
            insert_outfit_collection_item,
            remove_outfit_collection_item,
            remove_outfit_items_with_tag,
            force_apply_outfit_collection,
            get_kit_category,
            finalize_appearance,
            apply_appearance,
        })
        .is_err()
    {
        return;
    }
    // SAFETY: entry bytes matched and are whole instructions with no relative operand;
    // `player_ped_id_hook` has the handler signature and lives for the process; no title thread runs yet.
    match unsafe {
        winmac_loader::detour(
            player_ped_id,
            &PLAYER_PED_ID_ENTRY,
            &[],
            player_ped_id_hook as *const () as usize,
            &ORIGINAL,
        )
    } {
        Ok(()) => say(&format!(
            "on: {} natives found (npc-switch={}, wardrobe={}), PLAYER_PED_ID at title+{:#x}; press F4 for Mod Menu",
            WANTED.len(),
            if change_player_ped != 0 && get_closest_ped != 0 { "yes" } else { "no" },
            if wardrobe_ok { "yes" } else { "no" },
            player_ped_id - base,
        )),
        Err(e) => say(&format!("off: PLAYER_PED_ID not detoured: {e}")),
    }
}

/// The `.text` section as `(rva, size)`.
///
/// # Safety
/// A PE image is mapped at `base` for `size` bytes.
unsafe fn text_section(base: usize, size: usize) -> Option<(usize, usize)> {
    // SAFETY: headers of the mapped image, by contract.
    unsafe {
        let pe = base + (((base + 0x3C) as *const u32).read_unaligned() as usize);
        let sections = ((pe + 6) as *const u16).read_unaligned() as usize;
        let optional = ((pe + 20) as *const u16).read_unaligned() as usize;
        let first = pe + 24 + optional;
        (0..sections).find_map(|i| {
            let header = first + 40 * i;
            let name = std::slice::from_raw_parts(header as *const u8, 8);
            let virtual_size = ((header + 8) as *const u32).read_unaligned() as usize;
            let rva = ((header + 12) as *const u32).read_unaligned() as usize;
            (name.starts_with(b".text\0") && rva + virtual_size <= size).then_some((rva, virtual_size))
        })
    }
}

/// Resolves every native in `WANTED` and `OPTIONAL` as `(id, address)`, 0 unless unique.
///
/// # Safety
/// A PE image is mapped at `base` for `size` bytes, `text` inside it.
unsafe fn scan_natives(base: usize, size: usize, text: (usize, usize)) -> Vec<(u64, usize)> {
    let (t0, t1) = (base + text.0, base + text.0 + text.1);
    let mut found: Vec<(u64, usize)> = WANTED
        .iter()
        .chain(OPTIONAL.iter())
        .map(|&(id, _)| (id, 0))
        .collect();
    // SAFETY: headers and exception directory of the mapped image, by contract.
    unsafe {
        let pe = base + (((base + 0x3C) as *const u32).read_unaligned() as usize);
        let directory = pe + 24 + 112 + 3 * 8;
        let rva = (directory as *const u32).read_unaligned() as usize;
        let bytes = ((directory + 4) as *const u32).read_unaligned() as usize;
        if rva == 0 || rva + bytes > size {
            return found;
        }
        for i in 0..bytes / 12 {
            let entry = base + rva + 12 * i;
            let begin = base + (entry as *const u32).read_unaligned() as usize;
            let end = base + ((entry + 4) as *const u32).read_unaligned() as usize;
            if begin < t0 || end > t1 || end < begin + 0x10 {
                continue;
            }
            let Some(id) = handler_id(begin, end, t0, t1) else { continue };
            if let Some(slot) = found.iter_mut().find(|(f, _)| *f == id) {
                slot.1 = if slot.1 == 0 { begin } else { usize::MAX };
            }
        }
    }
    for slot in &mut found {
        if slot.1 == usize::MAX {
            slot.1 = 0;
        }
    }
    found
}

/// Returns the 64-bit native id embedded in `begin..end`, if it is a script native handler.
///
/// # Safety
/// `begin..end` and `t0..t1` are mapped code.
unsafe fn handler_id(begin: usize, end: usize, t0: usize, t1: usize) -> Option<u64> {
    let size = end - begin;
    // SAFETY: mapped code, by contract.
    let f = unsafe { std::slice::from_raw_parts(begin as *const u8, size) };
    let at = f[..size.min(0x50)].windows(4).position(|w| w == [0x83, 0x79, 0x10, 0x00])?;
    let mut target = None;
    for k in at + 4..(at + 16).min(size.saturating_sub(5)) {
        if f[k] == 0x78 {
            target = Some((begin + k + 2).wrapping_add_signed(f[k + 1] as i8 as isize));
            break;
        }
        if f[k] == 0x0F && f[k + 1] == 0x88 {
            let rel = i32::from_le_bytes(f[k + 2..k + 6].try_into().ok()?);
            target = Some((begin + k + 6).wrapping_add_signed(rel as isize));
            break;
        }
    }
    let target = target?;
    if target < t0 || target + 24 > t1 {
        return None;
    }
    // SAFETY: inside `.text`, checked above.
    let cold = unsafe { std::slice::from_raw_parts(target as *const u8, 24) };
    (0..14).find_map(|k| {
        ((cold[k] == 0x48 || cold[k] == 0x49) && (0xB8..=0xBF).contains(&cold[k + 1]))
            .then(|| u64::from_le_bytes(cold[k + 2..k + 10].try_into().expect("eight bytes")))
    })
}

/// Detour called in place of the `PLAYER_PED_ID` native handler.
unsafe extern "C" fn player_ped_id_hook(ctx: *mut NativeContext) {
    // SAFETY: the title passes its native context.
    let argc = if ctx.is_null() { -1 } else { unsafe { (*ctx).argc } };
    if argc >= 0
        && TICKING.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_ok()
    {
        if let Some(bound) = BOUND.get()
            && let Ok(mut state) = STATE.try_lock()
        {
            tick(bound, &mut state);
        }
        TICKING.store(false, Ordering::Release);
    }
    // SAFETY: `ORIGINAL` holds the displaced trampoline installed by `winmac_loader::detour`.
    unsafe {
        let original: Handler = std::mem::transmute(ORIGINAL.load(Ordering::Acquire));
        original(ctx);
    }
}

impl Bound {
    /// Calls native handler `handler` with `args` and returns the first four return cells.
    fn call_raw(&self, handler: usize, args: &[u64]) -> [u64; 4] {
        let mut cells = Cells([0; 32]);
        cells.0[..args.len()].copy_from_slice(args);
        let mut ret = Cells([0; 32]);
        let mut ctx = NativeContext {
            args: cells.0.as_mut_ptr(),
            ret: ret.0.as_mut_ptr(),
            argc: args.len() as i32,
            retc: 4,
        };
        // SAFETY: resolved native handler called on an active game script thread with stack buffers
        // that outlive the call.
        unsafe {
            let handler: Handler = std::mem::transmute(handler);
            handler(&mut ctx);
        }
        [ret.0[0], ret.0[1], ret.0[2], ret.0[3]]
    }

    fn call(&self, index: usize, args: &[u64]) -> [u64; 4] {
        let handler = if index == 0 { ORIGINAL.load(Ordering::Acquire) } else { self.natives[index] };
        self.call_raw(handler, args)
    }

    fn native(&self, id: u64) -> usize {
        WANTED.iter().position(|&(w, _)| w == id).expect("a wanted native")
    }

    fn int(&self, id: u64, args: &[u64]) -> i64 {
        i64::from(self.call(self.native(id), args)[0] as i32)
    }

    fn void(&self, id: u64, args: &[u64]) {
        self.call(self.native(id), args);
    }

    fn vector(&self, id: u64, args: &[u64]) -> Vec3 {
        let r = self.call(self.native(id), args);
        Vec3::from_cells(r[0], r[1])
    }

    fn exists(&self, e: Entity) -> bool {
        e != Entity(0, 0) && self.int(DOES_ENTITY_EXIST, &[e.0, e.1]) & 0xFF != 0
    }

    fn in_image(&self, p: u64) -> bool {
        (self.base as u64..(self.base + self.size) as u64).contains(&p)
    }

    fn wardrobe_ready(&self) -> bool {
        self.request_outfit_collection != 0
            && self.insert_outfit_collection_item != 0
            && self.finalize_appearance != 0
            && self.apply_appearance != 0
    }
}

fn tick(bound: &Bound, state: &mut State) {
    let frame = bound.int(GET_FRAME_COUNT, &[]);
    if frame == state.last_frame {
        return;
    }
    let thread = bound.int(GET_ID_OF_THIS_THREAD, &[]);
    if thread <= 0 || !state.elected(frame, thread) {
        return;
    }
    state.last_frame = frame;
    if !state.said_ready {
        state.said_ready = true;
        say("ready: press F4 for Mod Menu (or F10 -> Mods tab)");
    }

    let r = bound.call(0, &[]);
    let player = Entity(r[0], r[1]);
    let exists = player != Entity(0, 0) && bound.int(DOES_ENTITY_EXIST, &[player.0, player.1]) & 0xFF != 0;

    let god = winmac_hle::trainer::god();
    if exists && (god != state.god_on || (god && frame - state.god_at >= GOD_EVERY)) {
        bound.void(SET_ENTITY_INVINCIBLE, &[player.0, player.1, u64::from(god)]);
        bound.void(SET_ENTITY_CAN_BE_DAMAGED, &[player.0, player.1, u64::from(!god)]);
        if god != state.god_on {
            say(if god { "god mode on" } else { "god mode off" });
        }
        state.god_on = god;
        state.god_at = frame;
    }

    while let Some(action) = winmac_hle::trainer::take_action() {
        if !exists {
            continue;
        }
        match action {
            winmac_hle::trainer::ModAction::SwitchNearbyNpc => {
                state.npc.switch_nearby(bound, player, exists, frame);
            }
            winmac_hle::trainer::ModAction::RestoreOriginalNpc => {
                state.npc.restore_original(bound, player, exists, frame);
            }
            winmac_hle::trainer::ModAction::ScanNpcCatalog => {
                state.npc.scan_and_log_now(bound, player, exists);
            }
        }
    }

    if let Some((model, display_name)) = winmac_hle::trainer::take_npc_model() {
        state.npc.switch_to_model(bound, player, exists, frame, model, display_name);
    }

    state.npc.tick(bound, player, exists, frame);
    state.wardrobe.tick(bound, player, exists, frame);
}

/// Copies `out.len()` values from `at` if that memory is committed and readable.
fn read<T: Copy>(at: u64, out: &mut [T]) -> bool {
    let bytes = std::mem::size_of_val(out);
    if !readable(at, bytes) {
        return false;
    }
    // SAFETY: committed, readable memory, checked just above.
    unsafe { std::ptr::copy_nonoverlapping(at as *const u8, out.as_mut_ptr().cast::<u8>(), bytes) };
    true
}

#[repr(C)]
struct MemoryBasicInformation {
    base_address: usize,
    allocation_base: usize,
    allocation_protect: u32,
    partition_id: u16,
    region_size: usize,
    state: u32,
    protect: u32,
    kind: u32,
}

/// Whether `at..at + bytes` is committed memory that can be read.
fn readable(at: u64, bytes: usize) -> bool {
    const MEM_COMMIT: u32 = 0x1000;
    const PAGE_NOACCESS: u32 = 0x01;
    const PAGE_GUARD: u32 = 0x100;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn VirtualQuery(addr: *const core::ffi::c_void, info: *mut MemoryBasicInformation, size: usize) -> usize;
    }
    let (start, end) = (at as usize, (at as usize).wrapping_add(bytes));
    if start < 0x10000 || end < start {
        return false;
    }
    let mut p = start;
    while p < end {
        let mut info = MemoryBasicInformation {
            base_address: 0,
            allocation_base: 0,
            allocation_protect: 0,
            partition_id: 0,
            region_size: 0,
            state: 0,
            protect: 0,
            kind: 0,
        };
        // SAFETY: `VirtualQuery` only inspects address-space metadata.
        let got = unsafe { VirtualQuery(p as *const _, &mut info, size_of::<MemoryBasicInformation>()) };
        if got == 0
            || info.state != MEM_COMMIT
            || info.protect & (PAGE_GUARD | PAGE_NOACCESS) != 0
            || info.protect & 0xEE == 0
            || info.region_size == 0
        {
            return false;
        }
        p = info.base_address + info.region_size;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vector_cells_round_trip() {
        let v = Vec3 { x: 1.5, y: -2.25, z: 30.0 };
        let [a, b] = v.cells();
        let w = Vec3::from_cells(a, b);
        assert_eq!((w.x, w.y, w.z), (1.5, -2.25, 30.0));
    }

    #[test]
    fn election_picks_the_busiest_thread() {
        let mut s = State::new();
        let mut won = false;
        for frame in 0..=ELECT_FRAMES {
            s.elected(frame, 7);
            if frame % 2 == 0 {
                s.elected(frame, 9);
            }
            won = s.chosen == 7;
        }
        assert!(won);
        assert!(s.elected(ELECT_FRAMES + 1, 7));
        assert!(!s.elected(ELECT_FRAMES + 1, 9));
    }

    #[test]
    fn handler_id_reads_the_cold_block() {
        let mut code = vec![0x56, 0x48, 0x83, 0xEC, 0x20, 0x83, 0x79, 0x10, 0x00, 0x78, 0x02, 0xC3, 0x90];
        code.extend_from_slice(&[0x48, 0xB8]);
        code.extend_from_slice(&PLAYER_PED_ID.to_le_bytes());
        code.extend_from_slice(&[0xCC; 24]);
        let begin = code.as_ptr() as usize;
        let end = begin + 0x10;
        // SAFETY: our read-only test buffer.
        let id = unsafe { handler_id(begin, end, begin, begin + code.len()) };
        assert_eq!(id, Some(PLAYER_PED_ID));
    }
}
