//! In-game character & NPC body-switcher + live NPC model cataloger (`npc_catalog.csv`).
//!
//! Uses verified optional script natives (`GET_CLOSEST_PED`, `CHANGE_PLAYER_PED`,
//! `GET_PLAYER_INDEX`, `CLEAR_PED_TASKS`, `IS_PED_A_PLAYER`, `IS_PED_DEAD_OR_DYING`,
//! `GET_ENTITY_MODEL`).
//!
//! While playing with `WINMAC_TRAINER=1`, passively catalogs every unique nearby NPC model
//! hash encountered into `npc_catalog.csv` beside `winmac.exe`, preserving any custom
//! labels you add to the `label` column across runs.

use std::collections::HashMap;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::Instant;

use super::{
    Bound, Entity, GET_ENTITY_COORDS, GET_ENTITY_FORWARD_VECTOR, IS_ENTITY_DEAD, Vec3, read,
    readable, say,
};

/// One discovered NPC model entry stored in `npc_catalog.csv`.
#[derive(Clone, Debug, PartialEq)]
struct CatalogEntry {
    index: u32,
    model: u64,
    times_seen: u32,
    first_pos: [f32; 3],
    label: String,
}

enum ModelSpawn {
    Loading {
        model: u64,
        name: String,
        started_frame: i64,
        ticks: u32,
        restoring: bool,
    },
    WaitingSwap {
        model: u64,
        name: String,
        prev_player: Entity,
        started_frame: i64,
        restoring: bool,
    },
    WaitingPed {
        model: u64,
        name: String,
        task: u64,
        spawn_pos: [f32; 3],
        started_frame: i64,
        existing: Vec<Entity>,
    },
    Settling {
        ped: Entity,
        model: u64,
        name: String,
        frames_left: u8,
    },
}

pub(super) struct NpcSwitcher {
    original_ped: Option<Entity>,
    original_model: Option<u64>,
    recent: Vec<Entity>,
    pending: Option<(Entity, i64, bool)>,
    model_spawn: Option<ModelSpawn>,
    switches: u32,
    catalog_loaded: bool,
    catalog_path: Option<PathBuf>,
    catalog: Vec<CatalogEntry>,
    hash_names: Option<HashMap<u64, String>>,
    catalog_dirty: bool,
    last_scan: Option<Instant>,
    last_flush: Option<Instant>,
    scan_ring: usize,
}

impl NpcSwitcher {
    pub(super) const fn new() -> Self {
        Self {
            original_ped: None,
            original_model: None,
            recent: Vec::new(),
            pending: None,
            model_spawn: None,
            switches: 0,
            catalog_loaded: false,
            catalog_path: None,
            catalog: Vec::new(),
            hash_names: None,
            catalog_dirty: false,
            last_scan: None,
            last_flush: None,
            scan_ring: 0,
        }
    }

    fn ensure_catalog_loaded(&mut self) {
        if self.catalog_loaded {
            return;
        }
        self.catalog_loaded = true;
        let exe_dir = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf));
        if let Some(ref dir) = exe_dir {
            for fname in ["ped_hashes.tsv", "ped_models.tsv"] {
                let hp = dir.join(fname);
                if let Ok(text) = std::fs::read_to_string(&hp) {
                    let parsed = parse_hash_tsv(&text);
                    if !parsed.is_empty() {
                        say(&format!(
                            "npc catalog: loaded {} ped model names from {}",
                            parsed.len(),
                            hp.display()
                        ));
                        self.hash_names = Some(parsed);
                        break;
                    }
                }
            }
        }
        let path = exe_dir.map(|d| d.join("npc_catalog.csv"));
        if let Some(ref p) = path
            && let Ok(text) = std::fs::read_to_string(p)
        {
            self.catalog = parse_catalog_csv(&text);
            let mut filled = 0usize;
            for e in &mut self.catalog {
                if e.label.is_empty()
                    && let Some(name) = self.hash_names.as_ref().and_then(|m| m.get(&e.model))
                {
                    e.label = name.clone();
                    filled += 1;
                    self.catalog_dirty = true;
                }
            }
            if !self.catalog.is_empty() {
                say(&format!(
                    "npc catalog: loaded {} previously logged NPC models from {} ({filled} auto-named)",
                    self.catalog.len(),
                    p.display()
                ));
            }
        }
        self.catalog_path = path;
        winmac_hle::trainer::set_npc_catalog_count(self.catalog.len() as u32);
    }

    fn record_model(&mut self, model: u64, pos: [f32; 3]) -> Option<u32> {
        if model == 0 {
            return None;
        }
        if let Some(entry) = self.catalog.iter_mut().find(|e| e.model == model) {
            entry.times_seen = entry.times_seen.saturating_add(1);
            if entry.label.is_empty()
                && let Some(name) = self.hash_names.as_ref().and_then(|m| m.get(&model))
            {
                entry.label = name.clone();
                self.catalog_dirty = true;
            }
            return Some(entry.index);
        }
        let next_idx = self.catalog.iter().map(|e| e.index).max().unwrap_or(0) + 1;
        let auto_label = self
            .hash_names
            .as_ref()
            .and_then(|m| m.get(&model))
            .cloned()
            .unwrap_or_default();
        self.catalog.push(CatalogEntry {
            index: next_idx,
            model,
            times_seen: 1,
            first_pos: pos,
            label: auto_label,
        });
        self.catalog_dirty = true;
        winmac_hle::trainer::set_npc_catalog_count(self.catalog.len() as u32);
        Some(next_idx)
    }

    fn format_entry(&self, model: u64) -> String {
        if model == 0 {
            return format!("NPC #{}", self.switches);
        }
        let hex = format_model_hex(model);
        if let Some(e) = self.catalog.iter().find(|c| c.model == model) {
            if !e.label.is_empty() {
                return format!("#{} {} ({hex})", e.index, e.label);
            }
            return format!("#{} {hex}", e.index);
        }
        format!("NPC #{} ({hex})", self.switches)
    }

    fn flush_catalog(&mut self, force: bool) {
        if !self.catalog_dirty {
            return;
        }
        let now = Instant::now();
        if !force
            && let Some(prev) = self.last_flush
            && prev.elapsed().as_secs_f32() < 4.0
        {
            return;
        }
        self.last_flush = Some(now);
        let Some(ref path) = self.catalog_path else {
            return;
        };
        // Merge any custom labels the user edited on disk while the game is running!
        if let Ok(disk_text) = std::fs::read_to_string(path) {
            for disk_entry in parse_catalog_csv(&disk_text) {
                if !disk_entry.label.is_empty()
                    && let Some(mem) = self.catalog.iter_mut().find(|e| e.model == disk_entry.model)
                {
                    mem.label = disk_entry.label;
                }
            }
        }
        if let Err(e) = write_catalog_csv(path, &self.catalog) {
            say(&format!("npc catalog: failed to write {}: {e}", path.display()));
            return;
        }
        self.catalog_dirty = false;
    }

    pub(super) fn tick(&mut self, bound: &Bound, player: Entity, exists: bool, frame: i64) {
        self.ensure_catalog_loaded();
        self.tick_model_spawn(bound, player, exists, frame);

        // Passive background NPC cataloger: sweeps a small ring around the player every ~2.5 s
        // so walking or driving around the city automatically logs every unique NPC model hash.
        if exists && bound.get_closest_ped != 0 && bound.get_entity_model != 0 {
            let due = self
                .last_scan
                .is_none_or(|t| t.elapsed().as_secs_f32() >= 2.5);
            if due {
                self.last_scan = Some(Instant::now());
                let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                // Record the player's own model too on first scan so it's in the catalog!
                let pmod = entity_model(bound, player);
                if pmod != 0 && !self.catalog.iter().any(|e| e.model == pmod) {
                    let _ = self.record_model(pmod, [pos.x, pos.y, pos.z]);
                }
                let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
                let fl = fwd.x.hypot(fwd.y);
                let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
                let (rx, ry) = (fy, -fx);
                let ring = self.scan_ring % 3;
                self.scan_ring = self.scan_ring.wrapping_add(1);
                let found = probe_npcs_ring(bound, player, pos, (fx, fy), (rx, ry), ring);
                let before = self.catalog.len();
                for (cand, cp) in found {
                    let m = entity_model(bound, cand);
                    let _ = self.record_model(m, cp);
                }
                if self.catalog.len() > before {
                    say(&format!(
                        "npc catalog: +{} new NPC models ({} total logged in npc_catalog.csv)",
                        self.catalog.len() - before,
                        self.catalog.len()
                    ));
                }
                self.flush_catalog(false);
            }
        }

        let Some((target, started_frame, restoring)) = self.pending else {
            return;
        };
        if exists && player == target {
            self.pending = None;
            if restoring {
                winmac_hle::trainer::set_npc_status("Original Character");
                say("npc switch: restored original character!");
            } else {
                self.switches += 1;
                let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                let model = entity_model(bound, player);
                let _ = self.record_model(model, [pos.x, pos.y, pos.z]);
                self.flush_catalog(true);
                let label = self.format_entry(model);
                winmac_hle::trainer::set_npc_status(&label);
                say(&format!("npc switch: now controlling {label}"));
            }
            if bound.reset_entity_alpha != 0 {
                bound.call_raw(bound.reset_entity_alpha, &[player.0, player.1]);
            }
        } else if frame - started_frame == 10 && bound.change_player_ped != 0 && bound.exists(target) {
            let player_idx = if bound.get_player_index != 0 {
                bound.call_raw(bound.get_player_index, &[])[0] as i32
            } else {
                0
            };
            let ok = bound.call_raw(
                bound.change_player_ped,
                &[player_idx as u32 as u64, target.0, target.1, 1, 0, 0],
            )[0] & 0xFF
                != 0;
            say(&format!("npc switch: retry CHANGE_PLAYER_PED(b2=1, ret={ok})"));
        } else if frame - started_frame > 45 {
            self.pending = None;
            say("npc switch: CHANGE_PLAYER_PED did not swap within 45 frames (target may be busy or locked)");
        }
    }

    /// Requests, spawns, and switches player control into any character or animal
    /// by its 64-bit model hash (from the `[NPCs]` browser tab).
    pub(super) fn switch_to_model(
        &mut self,
        bound: &Bound,
        player: Entity,
        exists: bool,
        frame: i64,
        model: u64,
        name: String,
    ) {
        self.ensure_catalog_loaded();
        if !exists || model == 0 {
            return;
        }
        if bound.change_player_ped == 0 {
            say("npc switch: CHANGE_PLAYER_PED not available on this build");
            return;
        }
        if self.original_ped.is_none() {
            self.original_ped = Some(player);
        }
        if self.original_model.is_none() {
            let m = entity_model(bound, player);
            if m != 0 {
                self.original_model = Some(m);
            }
        }
        self.begin_model_switch(bound, player, frame, model, name, false);
    }

    fn begin_model_switch(
        &mut self,
        bound: &Bound,
        player: Entity,
        frame: i64,
        model: u64,
        name: String,
        restoring: bool,
    ) {
        if bound.request_model == 0 || bound.has_model_loaded == 0 || (bound.set_player_model == 0 && bound.create_ped == 0) {
            say(&format!("npc browser: model swap natives not bound — walk near '{name}' or use Switch to Nearby NPC"));
            winmac_hle::trainer::set_npc_status("Swap unavailable");
            return;
        }
        // Already playing as this exact model: avoid spawning a duplicate clone of ourselves.
        if !restoring && entity_model(bound, player) == model {
            say(&format!("npc browser: already controlling '{name}' ({})", format_model_hex(model)));
            winmac_hle::trainer::set_npc_status(&name);
            return;
        }
        // Debounce duplicate Enter presses while this exact model is already loading/spawning/settling.
        if let Some(ref cur) = self.model_spawn {
            let cur_model = match *cur {
                ModelSpawn::Loading { model, .. }
                | ModelSpawn::WaitingSwap { model, .. }
                | ModelSpawn::WaitingPed { model, .. }
                | ModelSpawn::Settling { model, .. } => model,
            };
            if cur_model == model {
                return;
            }
        }
        // Release any previous in-flight model before starting a new request.
        if let Some(prev) = self.model_spawn.take() {
            let prev_model = match prev {
                ModelSpawn::Loading { model, .. }
                | ModelSpawn::WaitingSwap { model, .. }
                | ModelSpawn::WaitingPed { model, .. }
                | ModelSpawn::Settling { model, .. } => model,
            };
            release_model(bound, prev_model);
        }
        // Fast path: if a living NPC of this exact model is already right nearby, switch straight into it!
        if !restoring && bound.change_player_ped != 0 && bound.get_closest_ped != 0 && bound.get_entity_model != 0 {
            let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
            let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
            let fl = fwd.x.hypot(fwd.y);
            let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
            let (rx, ry) = (fy, -fx);
            let nearby = discover_nearby_npcs_with_pos(bound, player, pos, (fx, fy), (rx, ry));
            if let Some(&(cand, _)) = nearby.iter().find(|&&(e, _)| entity_model(bound, e) == model) {
                say(&format!("npc browser: found existing nearby '{name}' ({}) — switching now!", format_model_hex(model)));
                self.perform_change_ped(bound, player, cand, frame, false);
                return;
            }
        }
        // Strict engine validation before requesting: prevents crashes on non-ped or missing hashes.
        if bound.is_model_valid != 0 && bound.call_raw(bound.is_model_valid, &[model])[0] & 0xFF == 0 {
            say(&format!("npc browser: '{name}' ({}) rejected by IS_MODEL_VALID — skipped safely", format_model_hex(model)));
            winmac_hle::trainer::set_npc_status(&format!("{name}: invalid"));
            return;
        }
        if bound.is_model_in_cdimage != 0 && bound.call_raw(bound.is_model_in_cdimage, &[model])[0] & 0xFF == 0 {
            say(&format!("npc browser: '{name}' ({}) not in cdimage — skipped safely", format_model_hex(model)));
            winmac_hle::trainer::set_npc_status(&format!("{name}: missing"));
            return;
        }
        if bound.is_model_a_ped != 0 && bound.call_raw(bound.is_model_a_ped, &[model])[0] & 0xFF == 0 {
            say(&format!("npc browser: '{name}' ({}) rejected by IS_MODEL_A_PED — skipped safely", format_model_hex(model)));
            winmac_hle::trainer::set_npc_status(&format!("{name}: not a ped"));
            return;
        }
        bound.call_raw(bound.request_model, &[model]);
        say(&format!("npc browser: requesting validated ped '{name}' ({})...", format_model_hex(model)));
        winmac_hle::trainer::set_npc_status(&format!("Loading {name}..."));
        self.model_spawn = Some(ModelSpawn::Loading {
            model,
            name,
            started_frame: frame,
            ticks: 0,
            restoring,
        });
    }

    fn tick_model_spawn(&mut self, bound: &Bound, player: Entity, exists: bool, frame: i64) {
        if !exists {
            return;
        }
        let Some(stage) = self.model_spawn.take() else {
            return;
        };
        match stage {
            ModelSpawn::Loading { model, name, started_frame, ticks, restoring } => {
                // Only swap once the real HAS_MODEL_LOADED confirms the ped model is resident.
                let loaded = bound.has_model_loaded != 0
                    && bound.call_raw(bound.has_model_loaded, &[model])[0] & 0xFF != 0;
                if !loaded {
                    if frame - started_frame >= 90 || ticks >= 90 {
                        release_model(bound, model);
                        say(&format!(
                            "npc browser: '{name}' ({}) did not finish streaming in 90 frames — aborted safely",
                            format_model_hex(model)
                        ));
                        winmac_hle::trainer::set_npc_status(&format!("{name}: unavailable"));
                        return;
                    }
                    if ticks % 10 == 0 {
                        bound.call_raw(bound.request_model, &[model]);
                    }
                    self.model_spawn = Some(ModelSpawn::Loading {
                        model,
                        name,
                        started_frame,
                        ticks: ticks + 1,
                        restoring,
                    });
                    return;
                }

                // Primary path in single-player: spawn the now-loaded ped cleanly and transfer control
                // via `CHANGE_PLAYER_PED` (avoids the dead `SET_PLAYER_MODEL` wait in SP free roam).
                if bound.create_ped != 0 && bound.change_player_ped != 0 {
                    let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                    let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
                    let fl = fwd.x.hypot(fwd.y);
                    let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
                    let (rx, ry) = (fy, -fx);
                    let heading = (-fx).atan2(fy);
                    let spawn_pos = [pos.x + fx * 2.4, pos.y + fy * 2.4, pos.z + 0.2];

                    let existing: Vec<Entity> = if bound.get_closest_ped != 0 {
                        probe_npcs_ring(bound, player, pos, (fx, fy), (rx, ry), 0)
                            .into_iter()
                            .map(|(e, _)| e)
                            .collect()
                    } else {
                        Vec::new()
                    };

                    let [xy, z] = Vec3 { x: spawn_pos[0], y: spawn_pos[1], z: spawn_pos[2] }.cells();
                    let r = bound.call_raw(
                        bound.create_ped,
                        &[model, xy, z, u64::from(heading.to_bits()), 0, 0, 0, 0, 0, 0, 0, 0, 0],
                    );
                    let direct = Entity(r[0], r[1]);
                    if direct != Entity(0, 0) && direct != player && bound.exists(direct) {
                        say(&format!(
                            "npc browser: CREATE_PED spawned '{name}' ({}) — settling 3 frames...",
                            format_model_hex(model)
                        ));
                        self.model_spawn = Some(ModelSpawn::Settling {
                            ped: direct,
                            model,
                            name,
                            frames_left: 3,
                        });
                    } else {
                        say(&format!(
                            "npc browser: CREATE_PED('{}', {}) queued (loaded, task=0x{:x}) — watching spawn...",
                            name,
                            format_model_hex(model),
                            r[0]
                        ));
                        self.model_spawn = Some(ModelSpawn::WaitingPed {
                            model,
                            name,
                            task: r[0],
                            spawn_pos,
                            started_frame: frame,
                            existing,
                        });
                    }
                    return;
                }

                // Fallback when CREATE_PED / CHANGE_PLAYER_PED is absent: enqueue via SET_PLAYER_MODEL.
                if bound.set_player_model != 0 {
                    let player_idx = if bound.get_player_index != 0 {
                        bound.call_raw(bound.get_player_index, &[])[0] as u8 as u64
                    } else {
                        0
                    };
                    if bound.reset_entity_alpha != 0 {
                        bound.call_raw(bound.reset_entity_alpha, &[player.0, player.1]);
                    }
                    bound.call_raw(bound.set_player_model, &[player_idx, model, 0]);
                    say(&format!(
                        "npc browser: SET_PLAYER_MODEL(player={player_idx}, '{name}', {}) queued safely!",
                        format_model_hex(model)
                    ));
                    self.model_spawn = Some(ModelSpawn::WaitingSwap {
                        model,
                        name,
                        prev_player: player,
                        started_frame: frame,
                        restoring,
                    });
                    return;
                }
            }
            ModelSpawn::WaitingSwap { model, name, prev_player, started_frame, restoring } => {
                let cur_model = entity_model(bound, player);
                let swapped = (cur_model != 0 && cur_model == model) || player != prev_player;
                if swapped {
                    release_model(bound, model);
                    if bound.reset_entity_alpha != 0 {
                        bound.call_raw(bound.reset_entity_alpha, &[player.0, player.1]);
                    }
                    if restoring {
                        self.original_ped = Some(player);
                        winmac_hle::trainer::set_npc_status("Original Character");
                        say(&format!("npc switch: restored original character ({}) via SET_PLAYER_MODEL!", format_model_hex(model)));
                    } else {
                        self.switches += 1;
                        let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                        let _ = self.record_model(model, [pos.x, pos.y, pos.z]);
                        self.flush_catalog(true);
                        winmac_hle::trainer::set_npc_status(&name);
                        say(&format!("npc browser: now playing as '{name}' ({})!", format_model_hex(model)));
                    }
                } else if frame - started_frame > 18 {
                    if !restoring && bound.create_ped != 0 && bound.change_player_ped != 0 {
                        // In single-player free roam SET_PLAYER_MODEL may be ignored; fall back to
                        // validated+loaded CREATE_PED + 8-frame settling + CHANGE_PLAYER_PED.
                        let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                        let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
                        let fl = fwd.x.hypot(fwd.y);
                        let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
                        let (rx, ry) = (fy, -fx);
                        let heading = (-fx).atan2(fy);
                        let spawn_pos = [pos.x + fx * 2.8, pos.y + fy * 2.8, pos.z + 0.25];
                        let existing: Vec<Entity> = if bound.get_closest_ped != 0 {
                            probe_npcs_ring(bound, player, pos, (fx, fy), (rx, ry), 0)
                                .into_iter()
                                .map(|(e, _)| e)
                                .collect()
                        } else {
                            Vec::new()
                        };
                        let [xy, z] = Vec3 { x: spawn_pos[0], y: spawn_pos[1], z: spawn_pos[2] }.cells();
                        let r = bound.call_raw(
                            bound.create_ped,
                            &[model, xy, z, u64::from(heading.to_bits()), 0, 0, 0, 0, 0, 0, 0, 0, 0],
                        );
                        let direct = Entity(r[0], r[1]);
                        if direct != Entity(0, 0) && direct != player && bound.exists(direct) {
                            say(&format!(
                                "npc browser: fallback CREATE_PED spawned '{name}' ({}) — settling...",
                                format_model_hex(model)
                            ));
                            self.model_spawn = Some(ModelSpawn::Settling {
                                ped: direct,
                                model,
                                name,
                                frames_left: 8,
                            });
                        } else {
                            say(&format!(
                                "npc browser: fallback CREATE_PED('{}', {}) queued (loaded) — watching spawn...",
                                name,
                                format_model_hex(model)
                            ));
                            self.model_spawn = Some(ModelSpawn::WaitingPed {
                                model,
                                name,
                                task: r[0],
                                spawn_pos,
                                started_frame: frame,
                                existing,
                            });
                        }
                    } else {
                        release_model(bound, model);
                        say(&format!(
                            "npc browser: SET_PLAYER_MODEL('{}', {}) did not complete in 18 frames",
                            name,
                            format_model_hex(model)
                        ));
                        winmac_hle::trainer::set_npc_status(&format!("{name}: skipped"));
                    }
                } else {
                    self.model_spawn = Some(ModelSpawn::WaitingSwap {
                        model,
                        name,
                        prev_player,
                        started_frame,
                        restoring,
                    });
                }
            }
            ModelSpawn::WaitingPed { model, name, task, spawn_pos, started_frame, existing } => {
                let mut hit: Option<Entity> = None;
                // 1. Direct exact handle from CREATE_PED's async task struct (works in any crowd or distance).
                if task != 0 && readable(task, 0x40) {
                    let mut q = [0u64; 8];
                    if read(task, &mut q) && ((q[2] >> 16) & 0xFF) == 5 {
                        let cand = Entity(q[5], q[6]);
                        if cand != Entity(0, 0) && cand != player && bound.exists(cand) {
                            hit = Some(cand);
                        }
                    }
                }
                // 2. Crowd-piercing multi-ring probe around spawn_pos + player (tight rings so bystanders
                //    don't shadow the newly spawned ped, plus wide 95 m sweep if pushed away by crowds).
                if hit.is_none() && bound.get_closest_ped != 0 {
                    let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
                    let elapsed = (frame - started_frame).max(0);
                    let [sx, sy, sz] = spawn_pos;
                    let ring_probes: [([f32; 3], f32); 10] = match elapsed % 3 {
                        0 => [
                            ([sx, sy, sz], 4.5),
                            ([sx + 3.2, sy, sz], 5.0),
                            ([sx - 3.2, sy, sz], 5.0),
                            ([sx, sy + 3.2, sz], 5.0),
                            ([sx, sy - 3.2, sz], 5.0),
                            ([sx + 2.4, sy + 2.4, sz], 5.0),
                            ([sx - 2.4, sy + 2.4, sz], 5.0),
                            ([sx + 2.4, sy - 2.4, sz], 5.0),
                            ([sx - 2.4, sy - 2.4, sz], 5.0),
                            ([pos.x, pos.y, pos.z], 10.0),
                        ],
                        1 => [
                            ([sx + 7.0, sy, sz], 9.0),
                            ([sx - 7.0, sy, sz], 9.0),
                            ([sx, sy + 7.0, sz], 9.0),
                            ([sx, sy - 7.0, sz], 9.0),
                            ([sx + 5.5, sy + 5.5, sz], 9.0),
                            ([sx - 5.5, sy + 5.5, sz], 9.0),
                            ([sx + 5.5, sy - 5.5, sz], 9.0),
                            ([sx - 5.5, sy - 5.5, sz], 9.0),
                            ([sx, sy, sz], 16.0),
                            ([pos.x, pos.y, pos.z], 24.0),
                        ],
                        _ => [
                            ([sx + 16.0, sy, sz], 18.0),
                            ([sx - 16.0, sy, sz], 18.0),
                            ([sx, sy + 16.0, sz], 18.0),
                            ([sx, sy - 16.0, sz], 18.0),
                            ([sx + 12.0, sy + 12.0, sz], 18.0),
                            ([sx - 12.0, sy + 12.0, sz], 18.0),
                            ([sx + 12.0, sy - 12.0, sz], 18.0),
                            ([sx - 12.0, sy - 12.0, sz], 18.0),
                            ([pos.x, pos.y, pos.z], 45.0),
                            ([pos.x, pos.y, pos.z], 95.0),
                        ],
                    };
                    let mut found = collect_probes(bound, player, pos, &ring_probes);
                    if elapsed % 4 == 3 {
                        let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
                        let fl = fwd.x.hypot(fwd.y);
                        let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
                        let (rx, ry) = (fy, -fx);
                        found.extend(discover_nearby_npcs_with_pos(bound, player, pos, (fx, fy), (rx, ry)));
                    }
                    // Prefer a newly spawned ped of the requested model that wasn't already standing there.
                    hit = found
                        .iter()
                        .map(|&(e, _)| e)
                        .find(|&e| !existing.contains(&e) && entity_model(bound, e) == model)
                        .or_else(|| {
                            found
                                .iter()
                                .map(|&(e, _)| e)
                                .find(|&e| entity_model(bound, e) == model)
                        });
                    if hit.is_none() {
                        hit = found
                            .iter()
                            .find(|&&(e, cp)| {
                                !existing.contains(&e)
                                    && (cp[0] - spawn_pos[0]).hypot(cp[1] - spawn_pos[1]) < 4.5
                            })
                            .map(|&(e, _)| e);
                    }
                }
                if let Some(cand) = hit {
                    say(&format!(
                        "npc browser: captured spawned '{name}' ({}) — settling 3 frames...",
                        format_model_hex(model)
                    ));
                    self.model_spawn = Some(ModelSpawn::Settling {
                        ped: cand,
                        model,
                        name,
                        frames_left: 3,
                    });
                } else if frame - started_frame > 90 {
                    release_model(bound, model);
                    say(&format!(
                        "npc browser: '{name}' ({}) did not spawn in 90 frames",
                        format_model_hex(model)
                    ));
                    winmac_hle::trainer::set_npc_status(&format!("{name}: no spawn"));
                } else {
                    self.model_spawn = Some(ModelSpawn::WaitingPed {
                        model,
                        name,
                        task,
                        spawn_pos,
                        started_frame,
                        existing,
                    });
                }
            }
            ModelSpawn::Settling { ped, model, name, frames_left } => {
                if !bound.exists(ped) || is_ped_dead(bound, ped) {
                    release_model(bound, model);
                    say(&format!(
                        "npc browser: spawned '{name}' ({}) died or despawned while settling — aborted safely",
                        format_model_hex(model)
                    ));
                    winmac_hle::trainer::set_npc_status(&format!("{name}: unstable"));
                    return;
                }
                if frames_left > 1 {
                    self.model_spawn = Some(ModelSpawn::Settling {
                        ped,
                        model,
                        name,
                        frames_left: frames_left - 1,
                    });
                    return;
                }
                release_model(bound, model);
                say(&format!(
                    "npc browser: '{name}' ({}) settled & alive — switching control!",
                    format_model_hex(model)
                ));
                self.perform_change_ped(bound, player, ped, frame, false);
            }
        }
    }

    fn perform_change_ped(&mut self, bound: &Bound, player: Entity, target: Entity, frame: i64, restoring: bool) {
        if !bound.exists(target) || is_ped_dead(bound, target) {
            say("npc switch: target ped no longer valid/alive — skipped safely");
            return;
        }
        let player_idx = if bound.get_player_index != 0 {
            bound.call_raw(bound.get_player_index, &[])[0] as i32
        } else {
            0
        };
        if bound.reset_entity_alpha != 0 {
            bound.call_raw(bound.reset_entity_alpha, &[player.0, player.1]);
            bound.call_raw(bound.reset_entity_alpha, &[target.0, target.1]);
        }
        if bound.clear_ped_tasks != 0 {
            bound.call_raw(bound.clear_ped_tasks, &[target.0, target.1, 1]);
        }
        let mut ok = bound.call_raw(
            bound.change_player_ped,
            &[player_idx as u32 as u64, target.0, target.1, 0, 0, 0],
        )[0] & 0xFF
            != 0;
        if !ok {
            ok = bound.call_raw(
                bound.change_player_ped,
                &[player_idx as u32 as u64, target.0, target.1, 1, 0, 0],
            )[0] & 0xFF
                != 0;
        }
        say(&format!(
            "npc switch: CHANGE_PLAYER_PED(prev=0x{:x}:0x{:x} -> target=0x{:x}:0x{:x}, ret={ok})",
            player.0, player.1, target.0, target.1
        ));
        self.pending = Some((target, frame, restoring));
    }

    /// Runs a full 360° area sweep right now and flushes every unique NPC model found to `npc_catalog.csv`.
    pub(super) fn scan_and_log_now(&mut self, bound: &Bound, player: Entity, exists: bool) -> usize {
        self.ensure_catalog_loaded();
        if !exists || bound.get_closest_ped == 0 || bound.get_entity_model == 0 {
            say("npc catalog: scan unavailable (player not ready or natives missing)");
            return 0;
        }
        let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
        let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
        let fl = fwd.x.hypot(fwd.y);
        let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
        let (rx, ry) = (fy, -fx);

        let before = self.catalog.len();
        let mut area_seen = 0usize;
        let _ = self.record_model(entity_model(bound, player), [pos.x, pos.y, pos.z]);
        for (cand, cp) in discover_nearby_npcs_with_pos(bound, player, pos, (fx, fy), (rx, ry)) {
            area_seen += 1;
            let m = entity_model(bound, cand);
            let _ = self.record_model(m, cp);
        }
        self.catalog_dirty = true;
        self.flush_catalog(true);
        let added = self.catalog.len().saturating_sub(before);
        say(&format!(
            "npc catalog: scanned {area_seen} nearby NPCs (+{added} new, {} total saved to npc_catalog.csv)",
            self.catalog.len()
        ));
        added
    }

    /// Finds the closest living nearby NPC (cycling through different people in the area!)
    /// and transfers full player control to that NPC via `CHANGE_PLAYER_PED`.
    pub(super) fn switch_nearby(&mut self, bound: &Bound, player: Entity, exists: bool, frame: i64) -> bool {
        self.ensure_catalog_loaded();
        if !exists {
            say("npc switch: no active player ped");
            return false;
        }
        if bound.change_player_ped == 0 || bound.get_closest_ped == 0 {
            say(&format!(
                "npc switch unavailable on this build (CHANGE_PLAYER_PED={}, GET_CLOSEST_PED={})",
                bound.change_player_ped != 0,
                bound.get_closest_ped != 0,
            ));
            winmac_hle::trainer::set_npc_status("Unavailable on build");
            return false;
        }

        if self.original_ped.is_none() {
            self.original_ped = Some(player);
        }
        if self.original_model.is_none() {
            let m = entity_model(bound, player);
            if m != 0 {
                self.original_model = Some(m);
            }
        }

        let pos = bound.vector(GET_ENTITY_COORDS, &[player.0, player.1, 1]);
        let fwd = bound.vector(GET_ENTITY_FORWARD_VECTOR, &[player.0, player.1]);
        let fl = fwd.x.hypot(fwd.y);
        let (fx, fy) = if fl > 0.05 { (fwd.x / fl, fwd.y / fl) } else { (0.0, 1.0) };
        let (rx, ry) = (fy, -fx);

        let discovered = discover_nearby_npcs_with_pos(bound, player, pos, (fx, fy), (rx, ry));
        if discovered.is_empty() {
            say("npc switch: no living NPCs found within 95 m — move closer to people/traffic and try again");
            return false;
        }

        // Catalog every discovered NPC in this sweep automatically!
        for &(cand, cp) in &discovered {
            let _ = self.record_model(entity_model(bound, cand), cp);
        }
        self.flush_catalog(true);

        // Prefer an NPC we haven't recently inhabited so repeated presses cycle across the crowd!
        let target = discovered
            .iter()
            .map(|&(e, _)| e)
            .find(|e| !self.recent.contains(e))
            .unwrap_or_else(|| {
                self.recent.clear();
                discovered[0].0
            });

        self.recent.push(target);
        if self.recent.len() > 24 {
            self.recent.remove(0);
        }

        let player_idx = if bound.get_player_index != 0 {
            bound.call_raw(bound.get_player_index, &[])[0] as i32
        } else {
            0
        };

        // Ensure both old and target peds are visible and free of AI tasks.
        if bound.reset_entity_alpha != 0 {
            bound.call_raw(bound.reset_entity_alpha, &[player.0, player.1]);
            bound.call_raw(bound.reset_entity_alpha, &[target.0, target.1]);
        }
        if bound.clear_ped_tasks != 0 {
            bound.call_raw(bound.clear_ped_tasks, &[target.0, target.1, 1]);
        }

        let mut ok = bound.call_raw(
            bound.change_player_ped,
            &[player_idx as u32 as u64, target.0, target.1, 0, 0, 0],
        )[0] & 0xFF
            != 0;
        if !ok {
            ok = bound.call_raw(
                bound.change_player_ped,
                &[player_idx as u32 as u64, target.0, target.1, 1, 0, 0],
            )[0] & 0xFF
                != 0;
        }

        let model = entity_model(bound, target);
        say(&format!(
            "npc switch: requesting CHANGE_PLAYER_PED(player={player_idx}, npc=0x{:x}:0x{:x}, model={}, candidates={}, ret={ok})",
            target.0,
            target.1,
            format_model_hex(model),
            discovered.len()
        ));
        self.pending = Some((target, frame, false));
        true
    }

    /// Switches player control back to the original character saved before the first hop.
    pub(super) fn restore_original(&mut self, bound: &Bound, player: Entity, exists: bool, frame: i64) -> bool {
        if let Some(orig) = self.original_ped {
            if exists && player == orig {
                say("npc switch: already controlling your original character");
                winmac_hle::trainer::set_npc_status("Original Character");
                return false;
            }
            if bound.change_player_ped != 0 && bound.exists(orig) && !is_ped_dead(bound, orig) {
                let player_idx = if bound.get_player_index != 0 {
                    bound.call_raw(bound.get_player_index, &[])[0] as i32
                } else {
                    0
                };
                if bound.reset_entity_alpha != 0 {
                    bound.call_raw(bound.reset_entity_alpha, &[orig.0, orig.1]);
                }
                if bound.clear_ped_tasks != 0 {
                    bound.call_raw(bound.clear_ped_tasks, &[orig.0, orig.1, 1]);
                }
                let mut ok = bound.call_raw(
                    bound.change_player_ped,
                    &[player_idx as u32 as u64, orig.0, orig.1, 0, 0, 0],
                )[0] & 0xFF
                    != 0;
                if !ok {
                    ok = bound.call_raw(
                        bound.change_player_ped,
                        &[player_idx as u32 as u64, orig.0, orig.1, 1, 0, 0],
                    )[0] & 0xFF
                        != 0;
                }
                say(&format!("npc switch: restoring original character ped (ret={ok})"));
                self.pending = Some((orig, frame, true));
                return true;
            }
        }
        if let Some(orig_model) = self.original_model
            && exists
            && bound.set_player_model != 0
        {
            self.begin_model_switch(bound, player, frame, orig_model, "Original Character".into(), true);
            return true;
        }
        say("npc switch: already controlling your original character");
        winmac_hle::trainer::set_npc_status("Original Character");
        false
    }
}

fn release_model(bound: &Bound, model: u64) {
    if bound.set_model_no_longer_needed != 0 && model != 0 {
        bound.call_raw(bound.set_model_no_longer_needed, &[model]);
    }
}

fn is_ped_dead(bound: &Bound, e: Entity) -> bool {
    if bound.int(IS_ENTITY_DEAD, &[e.0, e.1, 0]) & 0xFF != 0 {
        return true;
    }
    if bound.is_ped_dead_or_dying != 0
        && bound.call_raw(bound.is_ped_dead_or_dying, &[e.0, e.1])[0] & 0xFF != 0
    {
        return true;
    }
    false
}

fn entity_model(bound: &Bound, e: Entity) -> u64 {
    if bound.get_entity_model == 0 {
        return 0;
    }
    bound.call_raw(bound.get_entity_model, &[e.0, e.1])[0]
}

fn format_model_hex(model: u64) -> String {
    if model >> 32 != 0 {
        format!("0x{model:016X}")
    } else {
        format!("0x{model:08X}")
    }
}

/// Parses an optional user-supplied `ped_hashes.tsv` (`hex\tmodel[\tlabel]`) beside `winmac.exe`.
fn parse_hash_tsv(text: &str) -> HashMap<u64, String> {
    let mut map = HashMap::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let parts: Vec<&str> = trimmed.split('\t').collect();
        if parts.len() < 2 {
            continue;
        }
        let hex_clean = parts[0].trim().trim_start_matches("0x").trim_start_matches("0X");
        if let Ok(hash) = u64::from_str_radix(hex_clean, 16) {
            let name = parts.get(2).copied().unwrap_or(parts[1]).trim();
            if !name.is_empty() {
                map.entry(hash).or_insert_with(|| name.to_owned());
            }
        }
    }
    map
}

fn parse_catalog_csv(text: &str) -> Vec<CatalogEntry> {
    let mut out = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with("index,") {
            continue;
        }
        let mut parts = trimmed.splitn(7, ',');
        let Some(idx_s) = parts.next() else { continue };
        let Some(hex_s) = parts.next() else { continue };
        let Some(seen_s) = parts.next() else { continue };
        let Some(x_s) = parts.next() else { continue };
        let Some(y_s) = parts.next() else { continue };
        let Some(z_s) = parts.next() else { continue };
        let label = parts.next().unwrap_or("").trim().to_owned();

        let Ok(index) = idx_s.trim().trim_start_matches('#').parse::<u32>() else { continue };
        let hex_clean = hex_s.trim().trim_start_matches("0x").trim_start_matches("0X");
        let Ok(model) = u64::from_str_radix(hex_clean, 16) else { continue };
        let times_seen = seen_s.trim().parse::<u32>().unwrap_or(1);
        let first_pos = [
            x_s.trim().parse::<f32>().unwrap_or(0.0),
            y_s.trim().parse::<f32>().unwrap_or(0.0),
            z_s.trim().parse::<f32>().unwrap_or(0.0),
        ];
        if model != 0 && !out.iter().any(|e: &CatalogEntry| e.model == model) {
            out.push(CatalogEntry { index, model, times_seen, first_pos, label });
        }
    }
    out
}

fn write_catalog_csv(path: &Path, entries: &[CatalogEntry]) -> std::io::Result<()> {
    let mut f = std::fs::File::create(path)?;
    writeln!(f, "# WinMac Live NPC Model Catalog (auto-logged while playing)")?;
    writeln!(f, "# Tip: add your own description in the last column (label) — it is preserved across runs!")?;
    writeln!(f, "index,model_hex,times_seen,first_x,first_y,first_z,label")?;
    for e in entries {
        let safe_label = e.label.replace(['\r', '\n'], " ");
        writeln!(
            f,
            "{},{},{},{:.1},{:.1},{:.1},{}",
            e.index,
            format_model_hex(e.model),
            e.times_seen,
            e.first_pos[0],
            e.first_pos[1],
            e.first_pos[2],
            safe_label
        )?;
    }
    f.flush()
}

/// Lightweight 5-point slice sweep used by the passive background cataloger (zero frame hitch).
fn probe_npcs_ring(
    bound: &Bound,
    player: Entity,
    pos: Vec3,
    fwd: (f32, f32),
    right: (f32, f32),
    ring: usize,
) -> Vec<(Entity, [f32; 3])> {
    let probes: [([f32; 3], f32); 5] = match ring {
        0 => [
            ([pos.x + fwd.0 * 12.0, pos.y + fwd.1 * 12.0, pos.z], 24.0),
            ([pos.x + right.0 * 18.0, pos.y + right.1 * 18.0, pos.z], 28.0),
            ([pos.x - right.0 * 18.0, pos.y - right.1 * 18.0, pos.z], 28.0),
            ([pos.x - fwd.0 * 18.0, pos.y - fwd.1 * 18.0, pos.z], 28.0),
            ([pos.x, pos.y, pos.z], 40.0),
        ],
        1 => [
            ([pos.x + fwd.0 * 34.0, pos.y + fwd.1 * 34.0, pos.z], 38.0),
            ([pos.x + (fwd.0 + right.0) * 24.0, pos.y + (fwd.1 + right.1) * 24.0, pos.z], 34.0),
            ([pos.x + (fwd.0 - right.0) * 24.0, pos.y + (fwd.1 - right.1) * 24.0, pos.z], 34.0),
            ([pos.x + (-fwd.0 + right.0) * 24.0, pos.y + (-fwd.1 + right.1) * 24.0, pos.z], 34.0),
            ([pos.x + (-fwd.0 - right.0) * 24.0, pos.y + (-fwd.1 - right.1) * 24.0, pos.z], 34.0),
        ],
        _ => [
            ([pos.x + fwd.0 * 55.0, pos.y + fwd.1 * 55.0, pos.z], 50.0),
            ([pos.x + right.0 * 48.0, pos.y + right.1 * 48.0, pos.z], 48.0),
            ([pos.x - right.0 * 48.0, pos.y - right.1 * 48.0, pos.z], 48.0),
            ([pos.x - fwd.0 * 48.0, pos.y - fwd.1 * 48.0, pos.z], 48.0),
            ([pos.x, pos.y, pos.z], 90.0),
        ],
    };
    collect_probes(bound, player, pos, &probes)
}

/// Full 15-point multi-ring sweep around and ahead of the player, sorted by distance (nearest first).
pub(super) fn discover_nearby_npcs_with_pos(
    bound: &Bound,
    player: Entity,
    pos: Vec3,
    fwd: (f32, f32),
    right: (f32, f32),
) -> Vec<(Entity, [f32; 3])> {
    let probes: [([f32; 3], f32); 15] = [
        ([pos.x + fwd.0 * 6.0, pos.y + fwd.1 * 6.0, pos.z], 14.0),
        ([pos.x + fwd.0 * 14.0, pos.y + fwd.1 * 14.0, pos.z], 24.0),
        ([pos.x + fwd.0 * 28.0, pos.y + fwd.1 * 28.0, pos.z], 36.0),
        ([pos.x, pos.y, pos.z], 30.0),
        ([pos.x, pos.y, pos.z], 75.0),
        ([pos.x + right.0 * 14.0, pos.y + right.1 * 14.0, pos.z], 26.0),
        ([pos.x - right.0 * 14.0, pos.y - right.1 * 14.0, pos.z], 26.0),
        ([pos.x - fwd.0 * 14.0, pos.y - fwd.1 * 14.0, pos.z], 26.0),
        ([pos.x + (fwd.0 + right.0) * 16.0, pos.y + (fwd.1 + right.1) * 16.0, pos.z], 32.0),
        ([pos.x + (fwd.0 - right.0) * 16.0, pos.y + (fwd.1 - right.1) * 16.0, pos.z], 32.0),
        ([pos.x + (-fwd.0 + right.0) * 18.0, pos.y + (-fwd.1 + right.1) * 18.0, pos.z], 32.0),
        ([pos.x + (-fwd.0 - right.0) * 18.0, pos.y + (-fwd.1 - right.1) * 18.0, pos.z], 32.0),
        ([pos.x + fwd.0 * 48.0, pos.y + fwd.1 * 48.0, pos.z], 55.0),
        ([pos.x + right.0 * 40.0, pos.y + right.1 * 40.0, pos.z], 55.0),
        ([pos.x, pos.y, pos.z], 95.0),
    ];
    collect_probes(bound, player, pos, &probes)
}

fn collect_probes(
    bound: &Bound,
    player: Entity,
    pos: Vec3,
    probes: &[([f32; 3], f32)],
) -> Vec<(Entity, [f32; 3])> {
    let mut found: Vec<(Entity, [f32; 3], f32)> = Vec::new();
    let any_type = (-1i32) as u32 as u64;
    let filters: [(u64, u64, u64, u64, u64, u64); 3] = [
        (1, 0, 0, 0, any_type, 0),
        (1, 1, 0, 0, 0, any_type),
        (1, 1, 1, 1, any_type, 0),
    ];

    for &(pt, radius) in probes {
        let [xy, z] = Vec3 { x: pt[0], y: pt[1], z: pt[2] }.cells();
        let r_bits = u64::from(radius.to_bits());
        for &(p3, p4, p6, p7, p8, p9) in &filters {
            let mut out_guid = [0u64; 2];
            let out_ptr = out_guid.as_mut_ptr() as u64;
            let ret = bound.call_raw(
                bound.get_closest_ped,
                &[xy, z, r_bits, p3, p4, out_ptr, p6, p7, p8, p9],
            )[0];
            if ret & 0xFF == 0 {
                continue;
            }
            let cand = Entity(out_guid[0], out_guid[1]);
            if cand == Entity(0, 0) || cand == player || !bound.exists(cand) {
                continue;
            }
            if found.iter().any(|(e, _, _)| *e == cand) {
                break;
            }
            if bound.int(IS_ENTITY_DEAD, &[cand.0, cand.1, 0]) & 0xFF != 0 {
                continue;
            }
            if bound.is_ped_dead_or_dying != 0
                && bound.call_raw(bound.is_ped_dead_or_dying, &[cand.0, cand.1, 1])[0] & 0xFF != 0
            {
                continue;
            }
            if bound.is_ped_a_player != 0
                && bound.call_raw(bound.is_ped_a_player, &[cand.0, cand.1])[0] & 0xFF != 0
            {
                continue;
            }
            let cp = bound.vector(GET_ENTITY_COORDS, &[cand.0, cand.1, 1]);
            let d = (cp.x - pos.x).hypot(cp.y - pos.y);
            found.push((cand, [cp.x, cp.y, cp.z], d));
            break;
        }
    }

    found.sort_by(|a, b| a.2.total_cmp(&b.2));
    found.into_iter().map(|(e, cp, _)| (e, cp)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_csv_roundtrips_32bit_and_64bit_models_with_labels() {
        let entries = vec![
            CatalogEntry {
                index: 1,
                model: 0xAA45_4943,
                times_seen: 4,
                first_pos: [-2283.5, -5934.2, 3.4],
                label: "Beach Pedestrian".into(),
            },
            CatalogEntry {
                index: 2,
                model: 0x0001_2345_6789_ABCD,
                times_seen: 1,
                first_pos: [10.0, 20.0, 5.0],
                label: String::new(),
            },
        ];
        let tmp = std::env::temp_dir().join(format!("winmac-npc-cat-{}.csv", std::process::id()));
        write_catalog_csv(&tmp, &entries).unwrap();
        let parsed = parse_catalog_csv(&std::fs::read_to_string(&tmp).unwrap());
        let _ = std::fs::remove_file(&tmp);
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].index, 1);
        assert_eq!(parsed[0].model, 0xAA45_4943);
        assert_eq!(parsed[0].label, "Beach Pedestrian");
        assert_eq!(parsed[1].model, 0x0001_2345_6789_ABCD);
        assert_eq!(parsed[1].label, "");
    }
}
