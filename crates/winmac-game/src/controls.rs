//! Per-build title offsets for PC keyboard and mouse controls
//! (`winmac_hle::modules::title_controls`).
//!
//! Separated from the runtime logic so a new title build can be adapted
//! either here or via `[controls]` in a `WINMAC_TITLE_PROFILE` TOML file.

/// All title RVAs, globals, function entries, and struct/component offsets
/// needed by `title_controls`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TitleControlsTable {
    /// BLAKE3 prefix required when using the built-in table (`None` when
    /// loaded from a `WINMAC_TITLE_PROFILE` whose `[image] blake3` was
    /// already verified).
    pub build_hash_prefix: Option<String>,
    pub ui_frontend_active: usize,
    pub user_pause: usize,
    pub menu_pause: usize,
    pub sys_pause: usize,
    pub local_player: usize,
    pub ui_hud_mgr: usize,
    pub hud_std_state_vfn: usize,
    pub engine_time_ms: usize,
    pub look_pull: usize,
    pub look_pull_prologue: Vec<u8>,
    pub viewport_call_site: usize,
    pub viewport_from_frame: usize,
    pub frame_fov: usize,
    pub auto_center_call_site: usize,
    pub auto_center_update: usize,
    pub map_update_entry: usize,
    pub map_update_prologue: Vec<u8>,
    pub ped_comp_stride: usize,
    pub ped_comp_map: usize,
    pub ped_comp_pools: usize,
    pub ped_comp_veh_alt: usize,
    pub ped_comp_vehicle: usize,
    pub ped_in_vehicle_bit: u32,
    pub ped_pool: usize,
    pub entity_pool_ped: usize,
    pub global_comp_registry: usize,
    pub global_comp_reg_stride: usize,
    pub veh_seat_comp_slot_off: usize,
    pub entity_type_vehicle: u8,
    pub entity_type_ped: u8,
    pub invalid_handle_idx: u32,
    pub ped_comp_weapon: usize,
    pub weapon_unarmed_hash: u32,
}

impl TitleControlsTable {
    /// Built-in offsets for the supported build (`b99f876b74d4a77f`).
    #[must_use]
    pub fn built_in() -> Self {
        Self {
            build_hash_prefix: Some("b99f876b74d4a77f".to_owned()),
            ui_frontend_active: 0x0984_8c01,
            user_pause: 0x0abb_e2e0,
            menu_pause: 0x0abb_e2e1,
            sys_pause: 0x0744_6278,
            local_player: 0x0ab5_6e38,
            ui_hud_mgr: 0x0999_abd8,
            hud_std_state_vfn: 0x04df_8430,
            engine_time_ms: 0x0abb_ef40,
            look_pull: 0x00e4_e3d0,
            look_pull_prologue: vec![0x41, 0x57, 0x41, 0x56, 0x56, 0x57, 0x55, 0x53],
            viewport_call_site: 0x04a2_4896,
            viewport_from_frame: 0x0087_4e80,
            frame_fov: 0x50,
            auto_center_call_site: 0x007c_5ee1,
            auto_center_update: 0x00b6_9900,
            map_update_entry: 0x0232_2ea0,
            map_update_prologue: vec![0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54],
            ped_comp_stride: 0x0abb_eecc,
            ped_comp_map: 0x0abb_eed8,
            ped_comp_pools: 0x0abb_eee8,
            ped_comp_veh_alt: 0x46,
            ped_comp_vehicle: 0x47,
            ped_in_vehicle_bit: 0x20,
            ped_pool: 0x0abb_6918,
            entity_pool_ped: 0x0abb_e7d8,
            global_comp_registry: 0x0abb_f3b0,
            global_comp_reg_stride: 0x238,
            veh_seat_comp_slot_off: 0x77,
            entity_type_vehicle: 2,
            entity_type_ped: 3,
            invalid_handle_idx: 0x0001_ffff,
            ped_comp_weapon: 0x4b,
            weapon_unarmed_hash: 0xa271_9263,
        }
    }
}
