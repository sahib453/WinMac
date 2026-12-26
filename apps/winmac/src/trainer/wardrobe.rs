//! Modular clothing & outfit editor driven by the title's outfit collection streaming & apply pipeline.
//!
//! Real two-stage outfit lifecycle:
//! 1. Build a temporary outfit collection: allocate handle -> copy ped's current appearance
//!    -> clear conflicting slot categories (via `GET_KIT_CATEGORY` + `REMOVE_OUTFIT_COLLECTION_ITEM`)
//!    -> insert new modular garment(s) with their live variant hash from the kit registry
//!    -> start streaming (`real_stream_coll(coll, 6, ...)`).
//! 2. Poll each frame until the collection's loaded byte (`+0x7C`) becomes 1, then apply it
//!    directly to the ped (`real_apply_ped(cped, coll, ...)` + visual refresh), and release
//!    the collection handle after a short grace window so nothing is freed mid-apply.

use winmac_hle::trainer::{ClothingCategory, ClothingRequest};

use super::{Bound, Entity, GET_ENTITY_COORDS, GET_ENTITY_FORWARD_VECTOR, read, readable, say};

/// Known story protagonist model hashes for automatic clothing rig detection.
const MODEL_PLAYER_MALE: u64 = 0x6B13_B6B4_3F95_9856;
const MODEL_PLAYER_FEMALE: u64 = 0xFBF1_DAE4_1545_B75D;

/// Verified outfit slot category hashes returned by `GET_KIT_CATEGORY`.
pub(super) const TAG_HATS: u32 = 0x9925_C067;
pub(super) const TAG_HELMETS: u32 = 0x119F_1244;
pub(super) const TAG_BANDANAS: u32 = 0xB8F8_D0AE;
pub(super) const TAG_SHADES: u32 = 0xD49A_5421;
pub(super) const TAG_SPECS: u32 = 0xAA76_2282;
pub(super) const TAG_GOGGLES: u32 = 0x7A4C_DFC3;
pub(super) const TAG_MASKS: u32 = 0x7505_EF42;
pub(super) const TAG_JACKETS: u32 = 0xB82D_0DBA;
pub(super) const TAG_HOODIES: u32 = 0x70D4_BE6A;
pub(super) const TAG_SWEATSHIRTS: u32 = 0x690F_FEE0;
pub(super) const TAG_GILETS: u32 = 0xAC64_1C9A;
pub(super) const TAG_VESTS: u32 = 0x485E_E834;
pub(super) const TAG_TSHIRTS: u32 = 0xB717_4333;
pub(super) const TAG_SHIRTS: u32 = 0x1B3E_549C;
pub(super) const TAG_TANKTOPS: u32 = 0x3F50_F104;
pub(super) const TAG_PANTS: u32 = 0x1D4C_528A;
pub(super) const TAG_SHORTS: u32 = 0x9173_11A8;
pub(super) const TAG_SKIRTS: u32 = 0xA0E3_AB7F;
pub(super) const TAG_DRESS: u32 = 0xE067_789F;
pub(super) const TAG_FULLBODY: u32 = 0xAC82_AD6B;
pub(super) const TAG_SWIMSUIT: u32 = 0x1FA3_2872;
pub(super) const TAG_SHOES: u32 = 0xD7C6_BADD;
pub(super) const TAG_BOOTS: u32 = 0x777E_C6EF;
pub(super) const TAG_SOCKS: u32 = 0x7B42_0F92;
pub(super) const TAG_BODICE: u32 = 0x96B7_9275;
pub(super) const TAG_BRAS: u32 = 0xA997_270C;
pub(super) const TAG_UNDIES: u32 = 0x768B_C00A;
pub(super) const TAG_COSTUME: u32 = 0x596D_BAB8;
pub(super) const TAG_WRAPS: u32 = 0xBF71_8B3A;
pub(super) const TAG_ARMOR: u32 = 0xF8BB_65BE;
pub(super) const TAG_BACKPACKS: u32 = 0xA0D2_7180;
pub(super) const TAG_NECKLACES: u32 = 0x284F_1925;
pub(super) const TAG_NECKWEAR: u32 = 0x5FC2_9285;
pub(super) const TAG_BRACELETS: u32 = 0xE42F_A6F7;
pub(super) const TAG_WATCHES: u32 = 0x7FE8_4E9E;
pub(super) const TAG_PIERCINGS: u32 = 0x1B2A_E76C;
pub(super) const TAG_GLOVES: u32 = 0xEABE_0032;
pub(super) const TAG_HEADPHONES: u32 = 0xBCC9_A791;

const ALL_CLOTHING_TAGS: &[u32] = &[
    TAG_HATS,
    TAG_HELMETS,
    TAG_BANDANAS,
    TAG_MASKS,
    TAG_SHADES,
    TAG_SPECS,
    TAG_GOGGLES,
    TAG_JACKETS,
    TAG_GILETS,
    TAG_VESTS,
    TAG_HOODIES,
    TAG_SWEATSHIRTS,
    TAG_TSHIRTS,
    TAG_SHIRTS,
    TAG_TANKTOPS,
    TAG_BODICE,
    TAG_BRAS,
    TAG_WRAPS,
    TAG_PANTS,
    TAG_SHORTS,
    TAG_SKIRTS,
    TAG_UNDIES,
    TAG_DRESS,
    TAG_FULLBODY,
    TAG_COSTUME,
    TAG_SWIMSUIT,
    TAG_SHOES,
    TAG_BOOTS,
    TAG_SOCKS,
    TAG_ARMOR,
    TAG_BACKPACKS,
    TAG_NECKLACES,
    TAG_NECKWEAR,
    TAG_BRACELETS,
    TAG_WATCHES,
    TAG_PIERCINGS,
    TAG_GLOVES,
    TAG_HEADPHONES,
];

type KitLookupFn = unsafe extern "C" fn(u8, u32) -> u64;
type CollLookupFn = unsafe extern "C" fn(u32) -> u64;
type EntityToPedFn = unsafe extern "C" fn(*const [u64; 2]) -> u64;
type StreamCollFn = unsafe extern "C" fn(u32, u8, *const [u64; 4], *const [u64; 4]) -> u8;
type ApplyPedFn = unsafe extern "C" fn(u64, u32, *const [u64; 4], *const [u64; 4]) -> u8;
type GetVisualFn = unsafe extern "C" fn(u32) -> u64;
type RefreshVisualFn = unsafe extern "C" fn(u64);

const ZERO_CB: [u64; 4] = [0; 4];

enum PendingStage {
    Streaming {
        coll: u32,
        ped: Entity,
        label: String,
        started_frame: i64,
        attempts: u32,
    },
    ReleaseAfter {
        coll: u32,
        frames_left: u8,
    },
}

pub(super) struct WardrobeCtrl {
    last_rig_frame: i64,
    last_model: u64,
    helpers_resolved: bool,
    kit_lookup: usize,
    coll_lookup: usize,
    entity_to_ped: usize,
    stream_coll: usize,
    apply_ped: usize,
    get_visual: usize,
    refresh_visual: usize,
    pending: Option<PendingStage>,
}

impl WardrobeCtrl {
    pub(super) const fn new() -> Self {
        Self {
            last_rig_frame: i64::MIN,
            last_model: 0,
            helpers_resolved: false,
            kit_lookup: 0,
            coll_lookup: 0,
            entity_to_ped: 0,
            stream_coll: 0,
            apply_ped: 0,
            get_visual: 0,
            refresh_visual: 0,
            pending: None,
        }
    }

    fn ensure_helpers(&mut self, bound: &Bound) {
        if self.helpers_resolved {
            return;
        }
        self.helpers_resolved = true;

        // 1. kit_lookup(u8 table, u32 hash) from GET_KIT_CATEGORY -> inner -> 1st call
        if bound.get_kit_category != 0
            && let Some(inner) = nth_rel_call(bound, bound.get_kit_category, 0x60, 2)
            && let Some(lookup) = nth_rel_call(bound, inner, 0x30, 1)
        {
            self.kit_lookup = lookup;
        }

        // 2. stream_coll(u32 coll, u8 type=6, cb_ok, cb_fail) from FINALIZE_APPEARANCE -> inner -> call after `mov dl, 0x6`
        if bound.finalize_appearance != 0
            && let Some(inner) = nth_rel_call(bound, bound.finalize_appearance, 0x60, 2)
            && let Some(after_dl6) = find_bytes(inner, 0x160, &[0xB2, 0x06])
            && let Some(stream_fn) = nth_rel_call(bound, after_dl6 + 2, 0x60, 1)
        {
            self.stream_coll = stream_fn;
            // 3. coll_lookup(u32 coll) is the 2nd call in stream_coll (right after mutex lock).
            if let Some(lookup) = nth_rel_call(bound, stream_fn, 0x40, 2) {
                self.coll_lookup = lookup;
            }
        }

        // 4. entity_to_ped, apply_ped, get_visual, refresh_visual from APPLY_APPEARANCE -> inner
        if bound.apply_appearance != 0
            && let Some(inner) = nth_rel_call(bound, bound.apply_appearance, 0x60, 2)
        {
            // `lea rcx, [rsp+0x38]; mov esi, edx; call entity_to_ped`
            if let Some(ped_site) =
                find_bytes(inner, 0x90, &[0x48, 0x8D, 0x4C, 0x24, 0x38, 0x89, 0xD6, 0xE8])
                && let Some(to_ped) = rel_call_at(bound, ped_site + 7)
            {
                self.entity_to_ped = to_ped;
            }
            // `mov rcx, rdi; mov [r8+0x18], rax; call apply_ped`
            if let Some(site) = find_bytes(inner, 0x1D0, &[0x48, 0x89, 0xF9, 0x49, 0x89, 0x40, 0x18, 0xE8]) {
                if let Some(apply_fn) = rel_call_at(bound, site + 7) {
                    self.apply_ped = apply_fn;
                }
                // `mov ecx, [rdi+0x9c]; call get_visual`
                if let Some(vis_site) =
                    find_bytes(site + 12, 0x20, &[0x8B, 0x8F, 0x9C, 0x00, 0x00, 0x00, 0xE8])
                    && let Some(vis_fn) = rel_call_at(bound, vis_site + 6)
                {
                    self.get_visual = vis_fn;
                }
                // `test rax, rax; jne rel8` jumps to `mov rcx, rax; call refresh_visual`
                if let Some(jne_at) = find_bytes(site + 12, 0x30, &[0x48, 0x85, 0xC0, 0x75])
                    && readable((jne_at + 4) as u64, 1)
                {
                    let rel8 = unsafe { *((jne_at + 4) as *const i8) };
                    let target = (jne_at + 5).wrapping_add_signed(rel8 as isize);
                    if let Some(ref_site) = find_bytes(target, 0x10, &[0x48, 0x89, 0xC1, 0xE8])
                        && let Some(ref_fn) = rel_call_at(bound, ref_site + 3)
                    {
                        self.refresh_visual = ref_fn;
                    }
                }
            }
        }

        say(&format!(
            "wardrobe: helpers resolved (kit={}, coll={}, ped={}, stream={}, apply={}, refresh={})",
            self.kit_lookup != 0,
            self.coll_lookup != 0,
            self.entity_to_ped != 0,
            self.stream_coll != 0,
            self.apply_ped != 0,
            self.get_visual != 0 && self.refresh_visual != 0
        ));
    }

    fn resolve_kit_variant(&self, kit_hash: u32) -> Option<u32> {
        if self.kit_lookup == 0 || kit_hash == 0 {
            return None;
        }
        let lookup: KitLookupFn = unsafe { std::mem::transmute(self.kit_lookup) };
        let mut cur_hash = kit_hash;
        for _ in 0..8 {
            let rec = unsafe { lookup(0, cur_hash) };
            if rec == 0 || !readable(rec, 0x20) {
                return None;
            }
            let mut hdr = [0u32; 4];
            let mut ptr = [0u64; 1];
            if !read(rec, &mut hdr) || !read(rec + 0x10, &mut ptr) {
                return None;
            }
            let parent = hdr[1];
            let count = hdr[3] as i32;
            if count > 0 && ptr[0] != 0 && readable(ptr[0], 4) {
                let mut var = [0u32; 1];
                if read(ptr[0], &mut var) && var[0] != 0 {
                    return Some(var[0]);
                }
            }
            if parent == 0 || parent == cur_hash {
                return None;
            }
            cur_hash = parent;
        }
        None
    }

    fn collection_obj(&self, coll: u32) -> u64 {
        if self.coll_lookup == 0 || (coll as u16) == 0xFFFF {
            return 0;
        }
        let lookup: CollLookupFn = unsafe { std::mem::transmute(self.coll_lookup) };
        let obj = unsafe { lookup(coll) };
        if obj != 0 && readable(obj, 0x80) { obj } else { 0 }
    }

    fn collection_items(&self, coll: u32) -> Vec<(u32, u32)> {
        let obj = self.collection_obj(coll);
        if obj == 0 {
            return Vec::new();
        }
        let mut count = [0u32; 1];
        let mut items_ptr = [0u64; 1];
        if !read(obj + 0x4C, &mut count) || !read(obj + 0x50, &mut items_ptr) {
            return Vec::new();
        }
        let n = (count[0] as usize).min(128);
        if n == 0 || items_ptr[0] == 0 || !readable(items_ptr[0], n * 8) {
            return Vec::new();
        }
        let mut raw = vec![0u64; n];
        if !read(items_ptr[0], &mut raw) {
            return Vec::new();
        }
        raw.into_iter().map(|v| (v as u32, (v >> 32) as u32)).collect()
    }

    fn collection_flags(&self, coll: u32) -> (u8, bool, bool) {
        let obj = self.collection_obj(coll);
        if obj == 0 {
            return (0, false, false);
        }
        let mut flags = [0u8; 4];
        if !read(obj + 0x7B, &mut flags) {
            return (0, false, false);
        }
        // +0x7B = editable/open, +0x7C = loaded, +0x7D = finalized/streaming
        (flags[0], flags[1] != 0, flags[2] != 0)
    }

    fn collection_ready(&self, coll: u32) -> (bool, bool) {
        let (_, loaded, fin) = self.collection_flags(coll);
        (loaded, fin)
    }

    fn insert_item(&self, bound: &Bound, coll: u32, item_hash: u32) -> (bool, u32) {
        if let Some(variant) = self.resolve_kit_variant(item_hash) {
            let packed = u64::from(item_hash) | (u64::from(variant) << 32);
            let ok = bound.call_raw(
                bound.insert_outfit_collection_item,
                &[u64::from(coll), packed],
            )[0] & 0xFF
                != 0;
            if ok {
                return (true, variant);
            }
        }
        let ok = bound.call_raw(
            bound.insert_outfit_collection_item,
            &[u64::from(coll), u64::from(item_hash)],
        )[0] & 0xFF
            != 0;
        (ok, 0)
    }

    fn start_stream_and_apply(
        &mut self,
        bound: &Bound,
        player: Entity,
        coll: u32,
        label: String,
        frame: i64,
        resolve_deps: bool,
    ) {
        // Cancel any previous in-flight collection cleanly before starting the new one.
        if let Some(prev) = self.pending.take() {
            let prev_coll = match prev {
                PendingStage::Streaming { coll, .. } | PendingStage::ReleaseAfter { coll, .. } => coll,
            };
            self.release_collection(bound, prev_coll);
        }

        // Optional dependency resolution pass (skipped on RemoveSlot so stripped pieces aren't re-added).
        if resolve_deps && bound.force_apply_outfit_collection != 0 {
            let _ = bound.call_raw(
                bound.force_apply_outfit_collection,
                &[u64::from(coll), 0, player.0, player.1, 0],
            );
        }

        if self.stream_coll == 0 || self.apply_ped == 0 || self.entity_to_ped == 0 {
            say(&format!("wardrobe: '{label}' skipped — stream/apply helpers unavailable"));
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status("Helpers missing");
            return;
        }

        let (open_before, loaded_before, fin_before) = self.collection_flags(coll);
        // SAFETY: `stream_coll` is the engine's `bool(u32 coll, u8 type, Cb* onOk, Cb* onFail)`
        // resolved dynamically from `FINALIZE_APPEARANCE`, called on the elected script thread.
        let stream: StreamCollFn = unsafe { std::mem::transmute(self.stream_coll) };
        let ok = unsafe { stream(coll, 6, &ZERO_CB, &ZERO_CB) } != 0;
        let (open, loaded, fin) = self.collection_flags(coll);
        say(&format!(
            "wardrobe: streaming '{label}' (coll={coll}, pre=[{open_before},{loaded_before},{fin_before}], stream_ok={ok}, post=[{open},{loaded},{fin}])"
        ));
        if !ok && !loaded {
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status("Stream rejected");
            return;
        }
        winmac_hle::trainer::set_wardrobe_status(&format!("Loading {label}..."));
        self.pending = Some(PendingStage::Streaming {
            coll,
            ped: player,
            label,
            started_frame: frame,
            attempts: 0,
        });
    }

    fn tick_pending(&mut self, bound: &Bound, player: Entity, frame: i64) {
        let Some(stage) = self.pending.take() else {
            return;
        };
        match stage {
            PendingStage::Streaming { coll, ped, label, started_frame, attempts } => {
                let target = if bound.exists(ped) { ped } else { player };
                let (loaded, fin) = self.collection_ready(coll);
                let elapsed = frame - started_frame;
                if elapsed >= 300 {
                    let obj = self.collection_obj(coll);
                    let mut hdr = [0u32; 3];
                    if obj != 0 {
                        let _ = read(obj, &mut hdr);
                    }
                    say(&format!(
                        "wardrobe: '{label}' did not apply in 300 frames (coll={coll}, attempts={attempts}, loaded={loaded}, fin={fin}, req={:08X}:{:08X}:{:08X})",
                        hdr[0], hdr[1], hdr[2]
                    ));
                    self.release_collection(bound, coll);
                    winmac_hle::trainer::set_wardrobe_status("Stream timed out");
                    return;
                }
                // `loaded` (+0x7C) flips immediately when the streaming request is queued;
                // the actual meshes/textures stream asynchronously in the background and
                // `apply_ped` returns `false` until the request's loaded bitmask is ready.
                // Poll `apply_ped` every 2 frames until it succeeds and swaps the drawables.
                if !loaded || !fin || (elapsed > 0 && elapsed % 2 != 0) {
                    self.pending = Some(PendingStage::Streaming {
                        coll,
                        ped: target,
                        label,
                        started_frame,
                        attempts,
                    });
                    return;
                }

                let to_ped: EntityToPedFn = unsafe { std::mem::transmute(self.entity_to_ped) };
                let guid = [target.0, target.1];
                let cped = unsafe { to_ped(&guid) };
                if cped == 0 || !readable(cped, 0xA0) {
                    say(&format!("wardrobe: '{label}' aborted — could not resolve ped pointer"));
                    self.release_collection(bound, coll);
                    winmac_hle::trainer::set_wardrobe_status("Ped invalid");
                    return;
                }
                let apply: ApplyPedFn = unsafe { std::mem::transmute(self.apply_ped) };
                let applied = unsafe { apply(cped, coll, &ZERO_CB, &ZERO_CB) } != 0;
                if !applied {
                    self.pending = Some(PendingStage::Streaming {
                        coll,
                        ped: target,
                        label,
                        started_frame,
                        attempts: attempts + 1,
                    });
                    return;
                }
                if self.get_visual != 0 && self.refresh_visual != 0 {
                    let mut ped_id = [0u32; 1];
                    if read(cped + 0x9C, &mut ped_id) {
                        let get_vis: GetVisualFn = unsafe { std::mem::transmute(self.get_visual) };
                        let vis = unsafe { get_vis(ped_id[0]) };
                        if vis != 0 {
                            let refresh: RefreshVisualFn = unsafe { std::mem::transmute(self.refresh_visual) };
                            unsafe { refresh(vis) };
                        }
                    }
                }
                say(&format!(
                    "wardrobe: APPLIED '{label}' to ped in {elapsed} frames (coll={coll}, attempts={})!",
                    attempts + 1
                ));
                winmac_hle::trainer::set_wardrobe_status(&label);
                // Keep collection alive briefly while the render thread latches the updated drawables.
                self.pending = Some(PendingStage::ReleaseAfter { coll, frames_left: 45 });
            }
            PendingStage::ReleaseAfter { coll, frames_left } => {
                if frames_left > 1 {
                    self.pending = Some(PendingStage::ReleaseAfter { coll, frames_left: frames_left - 1 });
                } else {
                    self.release_collection(bound, coll);
                }
            }
        }
    }

    pub(super) fn tick(&mut self, bound: &Bound, player: Entity, exists: bool, frame: i64) {
        if !exists {
            return;
        }
        if bound.get_entity_model != 0 && (frame - self.last_rig_frame >= 45 || self.last_model == 0) {
            self.last_rig_frame = frame;
            let model = bound.call_raw(bound.get_entity_model, &[player.0, player.1])[0];
            if model != 0 && model != self.last_model {
                self.last_model = model;
                let rig = match model {
                    MODEL_PLAYER_MALE => 'M',
                    MODEL_PLAYER_FEMALE => 'F',
                    _ => 'A',
                };
                winmac_hle::trainer::set_player_rig(rig);
            }
        }

        self.tick_pending(bound, player, frame);

        if let Some(req) = winmac_hle::trainer::take_clothing() {
            self.ensure_helpers(bound);
            self.handle(bound, player, req, frame);
        }
    }

    fn handle(&mut self, bound: &Bound, player: Entity, req: ClothingRequest, frame: i64) {
        if !bound.wardrobe_ready() {
            say("wardrobe: outfit collection natives not available on this build");
            winmac_hle::trainer::set_wardrobe_status("Unavailable on build");
            return;
        }
        match req {
            ClothingRequest::EquipItem { hash, tag, category, name } => {
                self.equip_item(bound, player, hash, tag, category, &name, frame);
            }
            ClothingRequest::RemoveSlot { tags, label } => {
                self.remove_slot(bound, player, &tags, &label, frame);
            }
            ClothingRequest::ResetBaseOutfit => {
                self.reset_base_outfit(bound, player, frame);
            }
            ClothingRequest::CopyNearbyNpcOutfit => {
                self.copy_nearby_npc_outfit(bound, player, frame);
            }
            ClothingRequest::RandomOutfit { items } => {
                self.apply_item_bundle(bound, player, &items, "Random modular outfit", frame);
            }
        }
    }

    fn alloc_collection(&self, bound: &Bound) -> Option<u32> {
        let handle = bound.call_raw(bound.request_outfit_collection, &[])[0] as u32;
        if (handle as u16) == 0xFFFF {
            say("wardrobe: REQUEST_OUTFIT_COLLECTION returned invalid handle (0xFFFF)");
            return None;
        }
        Some(handle)
    }

    fn release_collection(&self, bound: &Bound, coll: u32) {
        if bound.release_outfit_collection != 0 && (coll as u16) != 0xFFFF {
            bound.call_raw(bound.release_outfit_collection, &[u64::from(coll)]);
        }
    }

    fn copy_current_appearance(&self, bound: &Bound, ped: Entity, coll: u32) -> bool {
        let mut ok = false;
        if bound.copy_appearance_to_collection != 0 {
            ok = bound.call_raw(
                bound.copy_appearance_to_collection,
                &[ped.0, ped.1, u64::from(coll)],
            )[0] & 0xFF
                != 0;
        }
        if bound.copy_ped_outfit_to_collection != 0 && (!ok || self.collection_items(coll).is_empty()) {
            let outfit_ok = bound.call_raw(
                bound.copy_ped_outfit_to_collection,
                &[ped.0, ped.1, u64::from(coll)],
            )[0] & 0xFF
                != 0;
            ok = ok || outfit_ok;
        }
        ok
    }

    /// Removes every item in `coll` whose live kit category (`GET_KIT_CATEGORY`) matches `categories`.
    fn clear_categories(&self, bound: &Bound, coll: u32, categories: &[u32]) -> usize {
        if categories.is_empty() {
            return 0;
        }
        let mut removed = 0usize;
        if bound.get_kit_category != 0 && bound.remove_outfit_collection_item != 0 {
            let worn = self.collection_items(coll);
            let mut cats = Vec::new();
            for &(kit_hash, _) in &worn {
                if kit_hash == 0 {
                    continue;
                }
                let cat = bound.call_raw(bound.get_kit_category, &[u64::from(kit_hash)])[0] as u32;
                if cat != 0 && !cats.contains(&cat) {
                    cats.push(cat);
                }
                if cat != 0 && categories.contains(&cat) {
                    let ok = bound.call_raw(
                        bound.remove_outfit_collection_item,
                        &[u64::from(coll), u64::from(kit_hash)],
                    )[0] & 0xFF
                        != 0;
                    if ok {
                        removed += 1;
                    }
                }
            }
            if !worn.is_empty() && removed == 0 {
                let sample: Vec<String> = cats.iter().take(16).map(|c| format!("{c:08X}")).collect();
                say(&format!(
                    "wardrobe: coll={coll} worn={} removed=0 cats=[{}]",
                    worn.len(),
                    sample.join(",")
                ));
            }
        }
        if removed == 0 && bound.remove_outfit_items_with_tag != 0 {
            for &tag in categories {
                if tag == 0 {
                    continue;
                }
                let ok = bound.call_raw(
                    bound.remove_outfit_items_with_tag,
                    &[u64::from(coll), u64::from(tag)],
                )[0] & 0xFF
                    != 0;
                if ok {
                    removed += 1;
                }
            }
        }
        removed
    }

    fn equip_item(
        &mut self,
        bound: &Bound,
        player: Entity,
        hash: u32,
        tag: u32,
        category: ClothingCategory,
        name: &str,
        frame: i64,
    ) {
        let Some(coll) = self.alloc_collection(bound) else {
            winmac_hle::trainer::set_wardrobe_status("Alloc failed");
            return;
        };
        let copied = self.copy_current_appearance(bound, player, coll);
        let clear = conflicting_tags_for(category, tag);
        let cleared = self.clear_categories(bound, coll, &clear);
        let (inserted, variant) = self.insert_item(bound, coll, hash);
        if !inserted {
            self.release_collection(bound, coll);
            say(&format!(
                "wardrobe: item '{name}' (0x{hash:08X}, var=0x{variant:08X}) rejected for current ped (copied={copied})"
            ));
            winmac_hle::trainer::set_wardrobe_status("Not compatible with ped");
            return;
        }
        say(&format!(
            "wardrobe: prepared '{name}' (0x{hash:08X}, var=0x{variant:08X}, cleared={cleared}, copied={copied})"
        ));
        self.start_stream_and_apply(bound, player, coll, name.to_owned(), frame, true);
    }

    fn remove_slot(&mut self, bound: &Bound, player: Entity, tags: &[u32], label: &str, frame: i64) {
        let Some(coll) = self.alloc_collection(bound) else {
            winmac_hle::trainer::set_wardrobe_status("Alloc failed");
            return;
        };
        let copied = self.copy_current_appearance(bound, player, coll);
        let expanded = expand_remove_tags(tags);
        let removed = self.clear_categories(bound, coll, &expanded);
        say(&format!(
            "wardrobe: removing slot '{label}' (copied={copied}, items_removed={removed})"
        ));
        if removed == 0 {
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status(&format!("Nothing in {label}"));
            return;
        }
        self.start_stream_and_apply(bound, player, coll, format!("Removed {label}"), frame, false);
    }

    fn reset_base_outfit(&mut self, bound: &Bound, player: Entity, frame: i64) {
        if bound.copy_ped_base_outfit_to_collection == 0 {
            say("wardrobe: base outfit native not available on this build");
            return;
        }
        let Some(coll) = self.alloc_collection(bound) else {
            return;
        };
        let copied = bound.call_raw(
            bound.copy_ped_base_outfit_to_collection,
            &[player.0, player.1, u64::from(coll)],
        )[0] & 0xFF
            != 0;
        if !copied {
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status("Reset failed");
            return;
        }
        self.start_stream_and_apply(bound, player, coll, "Base outfit".into(), frame, true);
    }

    fn copy_nearby_npc_outfit(&mut self, bound: &Bound, player: Entity, frame: i64) {
        if bound.get_closest_ped == 0 || bound.get_kit_category == 0 {
            say("wardrobe: nearby NPC outfit copy unavailable on this build");
            winmac_hle::trainer::set_wardrobe_status("Unavailable");
            return;
        }
        let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
        let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
        let fl = fwd.x.hypot(fwd.y);
        let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
        let (rx, ry) = (fy, -fx);
        let nearby = super::npc_switch::discover_nearby_npcs_with_pos(bound, player, pos, (fx, fy), (rx, ry));
        let Some(&(npc, _)) = nearby.first() else {
            say("wardrobe: no nearby NPC found to copy outfit from");
            winmac_hle::trainer::set_wardrobe_status("No NPC nearby");
            return;
        };
        // Read the NPC's outfit into a separate temporary collection so copying never wipes
        // the player's own head, face, eyes, hair, or body kits.
        let Some(npc_coll) = self.alloc_collection(bound) else {
            return;
        };
        let _ = self.copy_current_appearance(bound, npc, npc_coll);
        let npc_clothing: Vec<(u32, u32)> = self
            .collection_items(npc_coll)
            .into_iter()
            .filter(|&(kit, _)| {
                if kit == 0 {
                    return false;
                }
                let cat = bound.call_raw(bound.get_kit_category, &[u64::from(kit)])[0] as u32;
                cat != 0 && ALL_CLOTHING_TAGS.contains(&cat)
            })
            .collect();
        self.release_collection(bound, npc_coll);
        if npc_clothing.is_empty() {
            say("wardrobe: nearest NPC has no modular clothing items to copy");
            winmac_hle::trainer::set_wardrobe_status("No modular outfit");
            return;
        }
        let Some(coll) = self.alloc_collection(bound) else {
            return;
        };
        let copied = self.copy_current_appearance(bound, player, coll);
        let cleared = self.clear_categories(bound, coll, ALL_CLOTHING_TAGS);
        let mut added = 0usize;
        for (kit, variant) in npc_clothing {
            let ok = if variant != 0 {
                let packed = u64::from(kit) | (u64::from(variant) << 32);
                bound.call_raw(bound.insert_outfit_collection_item, &[u64::from(coll), packed])[0]
                    & 0xFF
                    != 0
            } else {
                self.insert_item(bound, coll, kit).0
            };
            if ok {
                added += 1;
            }
        }
        say(&format!(
            "wardrobe: prepared Copied NPC outfit (copied={copied}, cleared={cleared}, added={added})"
        ));
        if added == 0 {
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status("NPC outfit incompatible");
            return;
        }
        self.start_stream_and_apply(bound, player, coll, "Copied NPC outfit".into(), frame, true);
    }

    fn apply_item_bundle(&mut self, bound: &Bound, player: Entity, items: &[u32], label: &str, frame: i64) {
        if items.is_empty() {
            return;
        }
        let Some(coll) = self.alloc_collection(bound) else {
            return;
        };
        let copied = self.copy_current_appearance(bound, player, coll);
        let cleared = self.clear_categories(
            bound,
            coll,
            &[
                TAG_HATS,
                TAG_HELMETS,
                TAG_MASKS,
                TAG_SHADES,
                TAG_SPECS,
                TAG_JACKETS,
                TAG_GILETS,
                TAG_VESTS,
                TAG_HOODIES,
                TAG_SWEATSHIRTS,
                TAG_TSHIRTS,
                TAG_SHIRTS,
                TAG_TANKTOPS,
                TAG_BODICE,
                TAG_BRAS,
                TAG_WRAPS,
                TAG_PANTS,
                TAG_SHORTS,
                TAG_SKIRTS,
                TAG_UNDIES,
                TAG_DRESS,
                TAG_FULLBODY,
                TAG_COSTUME,
                TAG_SWIMSUIT,
                TAG_SHOES,
                TAG_BOOTS,
                TAG_SOCKS,
            ],
        );
        let mut added = 0usize;
        for &h in items {
            if h == 0 {
                continue;
            }
            let (ok, _) = self.insert_item(bound, coll, h);
            if ok {
                added += 1;
            }
        }
        say(&format!(
            "wardrobe: prepared {label} (copied={copied}, cleared={cleared}, added={added}/{})",
            items.len()
        ));
        if added == 0 {
            self.release_collection(bound, coll);
            winmac_hle::trainer::set_wardrobe_status("Randomize failed");
            return;
        }
        self.start_stream_and_apply(bound, player, coll, label.to_owned(), frame, true);
    }
}

fn expand_remove_tags(tags: &[u32]) -> Vec<u32> {
    let mut out = tags.to_vec();
    let mut add = |extra: &[u32]| {
        for &t in extra {
            if !out.contains(&t) {
                out.push(t);
            }
        }
    };
    if tags.contains(&TAG_TSHIRTS) {
        add(&[
            TAG_SHIRTS,
            TAG_TANKTOPS,
            TAG_HOODIES,
            TAG_SWEATSHIRTS,
            TAG_JACKETS,
            TAG_GILETS,
            TAG_VESTS,
            TAG_BODICE,
            TAG_BRAS,
            TAG_WRAPS,
            TAG_DRESS,
            TAG_FULLBODY,
            TAG_COSTUME,
            TAG_SWIMSUIT,
        ]);
    }
    if tags.contains(&TAG_PANTS) {
        add(&[
            TAG_SHORTS,
            TAG_SKIRTS,
            TAG_UNDIES,
            TAG_DRESS,
            TAG_FULLBODY,
            TAG_COSTUME,
            TAG_SWIMSUIT,
        ]);
    }
    if tags.contains(&TAG_SHOES) {
        add(&[TAG_BOOTS, TAG_SOCKS]);
    }
    if tags.contains(&TAG_NECKLACES) {
        add(&[
            TAG_NECKWEAR,
            TAG_BRACELETS,
            TAG_WATCHES,
            TAG_PIERCINGS,
            TAG_GLOVES,
            TAG_HEADPHONES,
        ]);
    }
    out
}

fn find_bytes(func: usize, max_len: usize, pat: &[u8]) -> Option<usize> {
    if func == 0 || pat.is_empty() || !readable(func as u64, max_len) {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(func as *const u8, max_len) };
    bytes.windows(pat.len()).position(|w| w == pat).map(|i| func + i)
}

fn rel_call_at(bound: &Bound, call_addr: usize) -> Option<usize> {
    if call_addr == 0 || !readable(call_addr as u64, 5) {
        return None;
    }
    let b = unsafe { std::slice::from_raw_parts(call_addr as *const u8, 5) };
    if b[0] != 0xE8 {
        return None;
    }
    let rel = i32::from_le_bytes(b[1..5].try_into().ok()?);
    let target = (call_addr + 5).wrapping_add_signed(rel as isize);
    bound.in_image(target as u64).then_some(target)
}

/// Follows the `n`-th (1-based) valid x86-64 `E8 rel32` call inside `func..func+max_len`
/// whose target lies inside the title's mapped image.
fn nth_rel_call(bound: &Bound, func: usize, max_len: usize, n: usize) -> Option<usize> {
    if func == 0 || !readable(func as u64, max_len) {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(func as *const u8, max_len) };
    let mut seen = 0usize;
    let mut i = 0usize;
    while i + 5 <= bytes.len() {
        if bytes[i] == 0xC3 || bytes[i] == 0xCC {
            break;
        }
        if bytes[i] == 0xE8 {
            // Skip ModRM `0xE8` inside shift/immediate instructions (`C1 E8`, `D1 E8`, `83 E8`).
            let is_modrm = i > 0 && matches!(bytes[i - 1], 0xC1 | 0xD1 | 0x83 | 0x81 | 0x0F);
            if !is_modrm
                && let Some(target) = rel_call_at(bound, func + i)
            {
                seen += 1;
                if seen == n {
                    return Some(target);
                }
                i += 5;
                continue;
            }
        }
        i += 1;
    }
    None
}

/// Slot categories to clear before inserting a new garment so old pieces in the same
/// clothing layer never clip through the newly equipped item.
fn conflicting_tags_for(category: ClothingCategory, item_tag: u32) -> Vec<u32> {
    let mut tags: Vec<u32> = match category {
        ClothingCategory::Tops | ClothingCategory::Shirts => vec![
            TAG_TSHIRTS,
            TAG_SHIRTS,
            TAG_TANKTOPS,
            TAG_BODICE,
            TAG_BRAS,
            TAG_WRAPS,
            TAG_DRESS,
            TAG_FULLBODY,
            TAG_COSTUME,
            TAG_SWIMSUIT,
        ],
        ClothingCategory::Jackets => vec![TAG_JACKETS, TAG_GILETS, TAG_VESTS, TAG_HOODIES, TAG_SWEATSHIRTS],
        ClothingCategory::Hoodies => vec![
            TAG_HOODIES,
            TAG_SWEATSHIRTS,
            TAG_JACKETS,
            TAG_TSHIRTS,
            TAG_SHIRTS,
            TAG_TANKTOPS,
            TAG_BODICE,
        ],
        ClothingCategory::Pants | ClothingCategory::Shorts | ClothingCategory::Skirts => vec![
            TAG_PANTS,
            TAG_SHORTS,
            TAG_SKIRTS,
            TAG_UNDIES,
            TAG_DRESS,
            TAG_FULLBODY,
            TAG_COSTUME,
            TAG_SWIMSUIT,
        ],
        ClothingCategory::Dresses | ClothingCategory::Swimwear => vec![
            TAG_DRESS,
            TAG_FULLBODY,
            TAG_COSTUME,
            TAG_SWIMSUIT,
            TAG_JACKETS,
            TAG_HOODIES,
            TAG_TSHIRTS,
            TAG_SHIRTS,
            TAG_TANKTOPS,
            TAG_BODICE,
            TAG_PANTS,
            TAG_SHORTS,
            TAG_SKIRTS,
        ],
        ClothingCategory::Shoes => vec![TAG_SHOES, TAG_BOOTS, TAG_SOCKS],
        ClothingCategory::Hats => vec![TAG_HATS, TAG_HELMETS, TAG_BANDANAS],
        ClothingCategory::Eyewear => vec![TAG_SHADES, TAG_SPECS, TAG_GOGGLES],
        ClothingCategory::Masks => vec![TAG_MASKS, TAG_BANDANAS],
        ClothingCategory::Armor => vec![TAG_ARMOR, TAG_BACKPACKS],
        ClothingCategory::Accessories => vec![
            TAG_NECKLACES,
            TAG_NECKWEAR,
            TAG_BRACELETS,
            TAG_WATCHES,
            TAG_PIERCINGS,
            TAG_GLOVES,
            TAG_HEADPHONES,
        ],
        _ => Vec::new(),
    };
    if item_tag != 0 && !tags.contains(&item_tag) {
        tags.push(item_tag);
    }
    tags
}
