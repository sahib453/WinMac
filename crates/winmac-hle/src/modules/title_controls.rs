//! What the keyboard and mouse controls need from the running title, for the supported build (RVAs from the
//! preferred base `0x140000000`; the image's BLAKE3 hash is checked): whether the player is at the wheel of a car,
//! boat or bike, whether the weapon wheel is up, and a direct 1:1 mouse camera.
//!
//! Ported (reduced) from LARP (github.com/larpcity/larp, `crates/larp-hle/src/vehicle.rs` and `mousehook.rs`,
//! GPL-3.0-or-later), which ported them from Darner (GPL-3.0, TrustNo1).
//!
//! On any other build nothing is read or hooked: the keys act as on foot and the mouse drives the right stick.
//! It also sees whether the map is open and can keep a vehicle's camera from re-centring.
//! `WINMAC_MOUSE_CAMERA=stick` leaves the camera unhooked.

/// The title as the last input poll saw it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Title {
    /// In the driver's seat of a car, boat or bike (not an aircraft).
    pub driving: bool,
    /// In the pilot's seat of a plane or helicopter.
    pub flying: bool,
    /// The world map is open.
    pub map: bool,
    /// Holding no weapon.
    pub unarmed: bool,
    /// Not in the front end or a pause menu.
    pub playing: bool,
}

/// Turns the reads and the mouse look hook on, using the given per-build
/// offset table (`winmac_game::controls::TitleControlsTable`).
///
/// # Safety
/// `base` is the mapped title image and no title thread runs yet.
#[cfg(windows)]
pub unsafe fn install_with_table(
    blake3_hex: &str,
    base: usize,
    table: winmac_game::controls::TitleControlsTable,
) {
    // SAFETY: the caller's promise.
    unsafe { image::install_with_table(blake3_hex, base, table) }
}

/// Turns the reads and the mouse look hook on using the built-in table, if the executable hash matches.
///
/// # Safety
/// `base` is the mapped title image and no title thread runs yet.
#[cfg(windows)]
pub unsafe fn install(blake3_hex: &str, base: usize) {
    // SAFETY: the caller's promise.
    unsafe { image::install_with_table(blake3_hex, base, winmac_game::controls::TitleControlsTable::built_in()) }
}

#[cfg(windows)]
pub(crate) use image::{add_motion, camera_live, drop_motion, look, set_auto_center, set_look, set_zoom};

#[cfg(not(windows))]
pub(crate) fn look() -> Title {
    Title {
        playing: true,
        ..Default::default()
    }
}

#[cfg(windows)]
mod image {
    use std::cell::RefCell;
    use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, AtomicUsize, Ordering};
    use std::sync::{LazyLock, Mutex, OnceLock};
    use std::time::Instant;

    use winmac_game::controls::TitleControlsTable;
    use winmac_loader::callhook::{self, Regs};

    use super::Title;

    static TABLE: OnceLock<TitleControlsTable> = OnceLock::new();

    #[inline]
    fn t() -> Option<&'static TitleControlsTable> {
        TABLE.get()
    }

    /// The aim zoom asked for, `f32` bits.
    static ZOOM_BITS: AtomicU32 = AtomicU32::new(0);

    pub(crate) fn set_zoom(zoom: f32) {
        ZOOM_BITS.store(zoom.to_bits(), Ordering::Relaxed);
    }

    /// Before the viewport is made: the copy's field of view narrowed by the zoom.
    unsafe extern "C" fn making_viewport(regs: *mut Regs) {
        let Some(tbl) = t() else {
            return;
        };
        // SAFETY: `callhook`'s saved registers.
        let frame = unsafe { (*regs).rdx } as usize;
        let zoom = f32::from_bits(ZOOM_BITS.load(Ordering::Relaxed));
        if frame == 0 || zoom <= 1.0 {
            return;
        }
        let at = (frame + tbl.frame_fov) as *mut f32;
        // SAFETY: the call's second argument, the title's own local copy of the camera frame.
        let fov = unsafe { at.read_unaligned() };
        if (1.0..130.0).contains(&fov) {
            let narrowed = 2.0 * ((fov.to_radians() / 2.0).tan() / zoom).atan();
            // SAFETY: as above.
            unsafe { at.write_unaligned(narrowed.to_degrees()) };
        }
    }

    const MAP_LIVE_US: u64 = 250_000;

    /// Radians per mouse count at speed 1.
    const CAMERA_SENS: f32 = 0.0015;
    /// The camera counts as live while the title asked for it this recently.
    const LIVE_US: u64 = 100_000;
    /// A second look camera that asks within this time gets the same motion.
    const BLEND_US: u64 = 1_500;

    /// The image, after hash verification (zero until verified).
    static BASE: AtomicUsize = AtomicUsize::new(0);
    static HOOKED: AtomicBool = AtomicBool::new(false);
    static AFTER: AtomicUsize = AtomicUsize::new(0);
    static WHEEL_OPEN: AtomicBool = AtomicBool::new(false);
    static PAUSED: AtomicBool = AtomicBool::new(false);
    static SPEED_BITS: AtomicU32 = AtomicU32::new(0x3f80_0000);
    static INVERT_Y: AtomicBool = AtomicBool::new(false);
    static KEEP_CAMERA: AtomicBool = AtomicBool::new(false);
    static AC_AFTER: AtomicUsize = AtomicUsize::new(0);
    static LAST_MAP_US: AtomicU64 = AtomicU64::new(0);
    static DRIVING: AtomicBool = AtomicBool::new(false);
    static CAM_DX: AtomicI32 = AtomicI32::new(0);
    static CAM_DY: AtomicI32 = AtomicI32::new(0);
    static LAST_LOOK_US: AtomicU64 = AtomicU64::new(0);
    static BLEND_LATCH: Mutex<(usize, u64, i32, i32)> = Mutex::new((0, 0, 0, 0));
    static START: LazyLock<Instant> = LazyLock::new(Instant::now);
    static ENV_SPEED: LazyLock<f64> = LazyLock::new(|| {
        std::env::var("WINMAC_MOUSE_SENS")
            .ok()
            .and_then(|v| v.trim().parse::<f64>().ok())
            .filter(|v| v.is_finite() && (0.1..=8.0).contains(v))
            .unwrap_or(1.0)
    });

    thread_local! {
        /// Calls of `look_pull` under way on this thread: `(real_ret, block)`.
        static LOOK_CALLS: RefCell<Vec<(u64, u64)>> = const { RefCell::new(Vec::new()) };
        /// Auto-center updates under way: `(real_ret, camera, heading, pitch)`.
        static CENTER_CALLS: RefCell<Vec<(u64, u64, f32, f32)>> = const { RefCell::new(Vec::new()) };
    }

    fn now_us() -> u64 {
        START.elapsed().as_micros() as u64 + 1
    }

    fn ptr_ok(at: u64) -> bool {
        at >= 0x1_0000 && (at >> 47) == 0 && (at & 3) == 0
    }

    /// The mapped image's size, from its headers.
    fn image_size(base: usize) -> usize {
        // SAFETY: a mapped image keeps its headers: `e_lfanew` at 0x3c, `SizeOfImage` at NT headers + 0x50.
        unsafe {
            let nt = base + ((base + 0x3c) as *const u32).read_unaligned() as usize;
            ((nt + 0x50) as *const u32).read_unaligned() as usize
        }
    }

    /// # Safety
    /// `base` is the mapped title image and no title thread runs yet.
    pub(super) unsafe fn install_with_table(
        blake3_hex: &str,
        base: usize,
        tbl: TitleControlsTable,
    ) {
        if let Some(prefix) = tbl.build_hash_prefix.as_deref()
            && !blake3_hex.to_ascii_lowercase().starts_with(prefix)
        {
            tracing::warn!("controls: unrecognized executable, skipping driving keys and direct mouse look");
            return;
        }
        let _ = TABLE.set(tbl);
        let Some(tbl) = t() else {
            return;
        };
        BASE.store(base, Ordering::Release);
        tracing::info!("controls: W / S are gas / brake at the wheel");
        // SAFETY: the caller's promise; each hook checks the bytes it replaces.
        unsafe { install_vehicle_and_map(base, tbl) };
        // SAFETY: the caller's promise; the bytes are checked to be that call first.
        match unsafe { callhook::redirect_call(base + tbl.viewport_call_site, base + tbl.viewport_from_frame, making_viewport) } {
            Ok(()) => tracing::info!("controls: scroll zoom hooked"),
            Err(e) => tracing::warn!(error = %e, "controls: scroll zoom not hooked"),
        }
        if std::env::var("WINMAC_MOUSE_CAMERA")
            .is_ok_and(|v| matches!(v.trim(), "0" | "off" | "stick"))
        {
            return;
        }
        if tbl.look_pull + tbl.look_pull_prologue.len() > image_size(base) {
            return;
        }
        let hooked = callhook::after_stub(look_returned).and_then(|stub| {
            AFTER.store(stub, Ordering::Relaxed);
            // SAFETY: the caller's promise; `hook_entry` checks the prologue before it writes.
            unsafe { callhook::hook_entry(base + tbl.look_pull, &tbl.look_pull_prologue, look_entered) }
        });
        match hooked {
            Ok(()) => {
                HOOKED.store(true, Ordering::Release);
                tracing::info!(
                    "controls: direct mouse look on (WINMAC_MOUSE_CAMERA=stick turns it off)"
                );
            }
            Err(e) => {
                tracing::warn!(error = %e, "controls: mouse look not hooked, the mouse drives the right stick")
            }
        }
    }

    /// # Safety
    /// As [`install_with_table`], for the table's build.
    unsafe fn install_vehicle_and_map(base: usize, tbl: &TitleControlsTable) {
        if tbl.map_update_entry + tbl.map_update_prologue.len() > image_size(base) {
            return;
        }
        // SAFETY: the caller's promise; `hook_entry` checks the prologue before it writes.
        if let Err(e) = unsafe {
            callhook::hook_entry(base + tbl.map_update_entry, &tbl.map_update_prologue, map_updated)
        } {
            tracing::warn!(error = %e, "controls: the map is not hooked, the mouse is as in play on it");
        }
        let hooked = callhook::after_stub(center_returned).and_then(|stub| {
            AC_AFTER.store(stub, Ordering::Relaxed);
            // SAFETY: the caller's promise; `redirect_call` checks the call's bytes before it writes.
            unsafe {
                callhook::redirect_call(
                    base + tbl.auto_center_call_site,
                    base + tbl.auto_center_update,
                    center_entered,
                )
            }
        });
        if let Err(e) = hooked {
            tracing::warn!(error = %e, "controls: camera auto-center not hooked, the title's stays");
        }
    }

    unsafe extern "C" fn map_updated(_: *mut Regs) {
        LAST_MAP_US.store(now_us(), Ordering::Relaxed);
    }

    /// Before the auto-center update: with auto-center off and the player driving or flying, the heading and pitch
    /// it follows are kept, to be put back after it.
    unsafe extern "C" fn center_entered(regs: *mut Regs) {
        // SAFETY: `callhook`'s saved volatile registers and stack return slot.
        let regs = unsafe { &mut *regs };
        let ac = regs.rcx;
        if !KEEP_CAMERA.load(Ordering::Relaxed)
            || !DRIVING.load(Ordering::Relaxed)
            || (regs.rdx & 0xff) != 0
            || !ptr_ok(ac)
        {
            return;
        }
        // SAFETY: `ac + 0xd8` / `0xe0` hold pointers to the current heading and pitch, each checked.
        let (h, p) = unsafe {
            let h = ((ac + 0xd8) as *const u64).read_unaligned();
            let p = ((ac + 0xe0) as *const u64).read_unaligned();
            if !ptr_ok(h) || !ptr_ok(p) {
                return;
            }
            (
                (h as *const f32).read_unaligned(),
                (p as *const f32).read_unaligned(),
            )
        };
        if h.is_finite() && p.is_finite() {
            CENTER_CALLS.with(|c| c.borrow_mut().push((regs.ret, ac, h, p)));
            regs.ret = AC_AFTER.load(Ordering::Relaxed) as u64;
        }
    }

    unsafe extern "C" fn center_returned(_rax: u64, slot: *mut u64) {
        let Some((ret, ac, h, p)) = CENTER_CALLS.with(|c| c.borrow_mut().pop()) else {
            tracing::error!("controls: the auto-center hook lost a return address");
            std::process::abort();
        };
        // SAFETY: the after stub's return-address slot on the stack.
        unsafe { *slot = ret };
        let out = [h, p, 0.0f32, 0.0f32];
        // SAFETY: `ac` is the live auto-center whose update just returned; its output pointer is checked, and its
        // four damped springs are put at rest at the kept values.
        unsafe {
            let to = ((ac + 0xe8) as *const u64).read_unaligned();
            if ptr_ok(to) {
                (to as *mut [f32; 4]).write_unaligned(out);
            }
            let a = ac as *mut u8;
            a.add(0xf0).cast::<[f32; 4]>().write_unaligned(out);
            for (at, value) in [(0x48, 0.0), (0x64, 0.0), (0x80, h), (0x9c, p)] {
                let spring = a.add(at);
                spring.cast::<f32>().write_unaligned(value);
                spring.add(0x04).cast::<f32>().write_unaligned(0.0);
                spring.add(0x10).cast::<f32>().write_unaligned(value);
                spring.add(0x18).cast::<f32>().write_unaligned(1.0);
            }
            a.add(0x178).cast::<f32>().write_unaligned(0.0);
        }
    }

    /// Off: the camera in a vehicle stays where it was left.
    pub(crate) fn set_auto_center(on: bool) {
        KEEP_CAMERA.store(!on, Ordering::Relaxed);
    }

    /// What the controls ask of the mouse look.
    pub(crate) fn set_look(paused: bool, speed: f32, invert_y: bool) {
        PAUSED.store(paused, Ordering::Relaxed);
        SPEED_BITS.store(speed.to_bits(), Ordering::Relaxed);
        INVERT_Y.store(invert_y, Ordering::Relaxed);
    }

    /// Reads the title's state; called by the input poll.
    pub(crate) fn look() -> Title {
        let base = BASE.load(Ordering::Acquire);
        if base == 0 {
            return Title {
                playing: true,
                ..Default::default()
            };
        }
        let last_map = LAST_MAP_US.load(Ordering::Relaxed);
        let map = last_map != 0 && now_us().saturating_sub(last_map) < MAP_LIVE_US;
        // SAFETY: `base` is the verified image; every pointer is checked before it is read through.
        let (playing, seat, wheel, unarmed) = unsafe {
            let playing = in_play(base);
            if playing && !map {
                log_hud(base);
                (true, seat(base), wheel_shown(base), unarmed(base))
            } else {
                (playing, None, false, false)
            }
        };
        WHEEL_OPEN.store(wheel, Ordering::Relaxed);
        if DRIVING.swap(seat.is_some(), Ordering::Relaxed) != seat.is_some() {
            tracing::info!(
                driving = seat.is_some(),
                aircraft = seat == Some(true),
                "controls: seat changed"
            );
        }
        // Each change of the map and the menus is logged (which the mouse and keys follow).
        static SHOWN: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0xff);
        let shown = u8::from(map) | u8::from(playing) << 1;
        if SHOWN.swap(shown, Ordering::Relaxed) != shown {
            tracing::info!(map, playing, "controls: map / menu state changed");
        }
        Title {
            driving: seat == Some(false),
            flying: seat == Some(true),
            map,
            unarmed,
            playing,
        }
    }

    /// Raw mouse motion, in the host's counts.
    pub(crate) fn add_motion(dx: i32, dy: i32) {
        if HOOKED.load(Ordering::Relaxed) {
            CAM_DX.fetch_add(dx, Ordering::Relaxed);
            CAM_DY.fetch_add(dy, Ordering::Relaxed);
        }
    }

    /// Drops motion not yet given to the camera (the mouse was let go).
    pub(crate) fn drop_motion() {
        CAM_DX.store(0, Ordering::Relaxed);
        CAM_DY.store(0, Ordering::Relaxed);
    }

    fn wheel_up() -> bool {
        PAUSED.load(Ordering::Relaxed) || WHEEL_OPEN.load(Ordering::Relaxed)
    }

    /// The mouse turns the camera directly now; otherwise it goes to the right stick.
    pub(crate) fn camera_live() -> bool {
        let last = LAST_LOOK_US.load(Ordering::Relaxed);
        HOOKED.load(Ordering::Relaxed)
            && last != 0
            && now_us().saturating_sub(last) < LIVE_US
            && !wheel_up()
    }

    /// The motion since the last hand-out; repeated for the second camera that asks within [`BLEND_US`]. Motion
    /// gathered while the camera was not asked for (menus, the map) is dropped, so the view does not jump.
    fn take_motion(block: usize) -> (i32, i32) {
        let now = now_us();
        let last = LAST_LOOK_US.swap(now, Ordering::Relaxed);
        let mut latch = BLEND_LATCH.lock().unwrap_or_else(|e| e.into_inner());
        let (last_block, last_us, last_dx, last_dy) = *latch;
        if block != last_block && last_block != 0 && now.saturating_sub(last_us) < BLEND_US {
            return (last_dx, last_dy);
        }
        let dx = CAM_DX.swap(0, Ordering::AcqRel);
        let dy = CAM_DY.swap(0, Ordering::AcqRel);
        let (dx, dy) = if last == 0 || now.saturating_sub(last) >= LIVE_US {
            (0, 0)
        } else {
            (dx, dy)
        };
        *latch = (block, now, dx, dy);
        (dx, dy)
    }

    unsafe extern "C" fn look_entered(regs: *mut Regs) {
        // SAFETY: `callhook`'s saved volatile registers and stack return slot.
        let regs = unsafe { &mut *regs };
        let block = regs.rcx;
        if !ptr_ok(block) {
            return;
        }
        LOOK_CALLS.with(|c| c.borrow_mut().push((regs.ret, block)));
        regs.ret = AFTER.load(Ordering::Relaxed) as u64;
    }

    unsafe extern "C" fn look_returned(_rax: u64, slot: *mut u64) {
        let Some((ret, block)) = LOOK_CALLS.with(|c| c.borrow_mut().pop()) else {
            tracing::error!("controls: the mouse look hook lost a return address");
            std::process::abort();
        };
        // SAFETY: the after stub's return-address slot on the stack.
        unsafe { *slot = ret };
        if wheel_up() {
            drop_motion();
            LAST_LOOK_US.store(now_us(), Ordering::Relaxed);
            return;
        }
        let (dx, dy) = take_motion(block as usize);
        if dx == 0 && dy == 0 {
            return;
        }
        let _ = std::panic::catch_unwind(|| {
            let Some(tbl) = t() else {
                return;
            };
            let base = BASE.load(Ordering::Relaxed);
            let speed = f32::from_bits(SPEED_BITS.load(Ordering::Relaxed));
            let sens = CAMERA_SENS
                * speed
                * crate::modules::gameinput::controls::mouse_speed(*ENV_SPEED) as f32;
            let invert = INVERT_Y.load(Ordering::Relaxed);
            // SAFETY: `block` is the live look input block whose callee just filled `+0x00..+0x38`;
            // `base + tbl.engine_time_ms` lies inside the mapped image.
            unsafe {
                let zoom = |at: usize| {
                    let z = (block as *const u8).add(at).cast::<f32>().read_unaligned();
                    if z.is_finite() && (0.02..=2.0).contains(&z) {
                        z
                    } else {
                        1.0
                    }
                };
                // The mouse right turns clockwise (-heading), the mouse up raises the pitch.
                let dh = -(dx as f32) * sens * zoom(0x30);
                let dp = if invert { dy as f32 } else { -(dy as f32) } * sens * zoom(0x34);
                let heading = (block as *mut u8).cast::<f32>();
                let pitch = (block as *mut u8).add(0x04).cast::<f32>();
                let (h, p) = (heading.read_unaligned(), pitch.read_unaligned());
                heading.write_unaligned(if h.is_finite() { h + dh } else { dh });
                pitch.write_unaligned(if p.is_finite() { p + dp } else { dp });
                // The block's "looked lately" fields, as for a stick that moved.
                let now_ms = ((base + tbl.engine_time_ms) as *const u32).read_unaligned();
                (block as *mut u8)
                    .add(0x8c)
                    .cast::<f32>()
                    .write_unaligned(1.0);
                (block as *mut u8)
                    .add(0x90)
                    .cast::<u32>()
                    .write_unaligned(now_ms);
                (block as *mut u8).add(0x94).write(1);
            }
        });
    }

    /// # Safety
    /// `base` is the verified image.
    unsafe fn in_play(base: usize) -> bool {
        let Some(tbl) = t() else {
            return false;
        };
        // SAFETY: `.data` globals of the image.
        unsafe {
            *((base + tbl.ui_frontend_active) as *const u8) == 0
                && *((base + tbl.user_pause) as *const u8) == 0
                && *((base + tbl.menu_pause) as *const u8) == 0
                && *((base + tbl.sys_pause) as *const u8) == 0
                && ((base + tbl.local_player) as *const u64).read_unaligned() != 0
        }
    }

    /// The title shows its weapon / equipment wheel (the HUD manager's `hud_quick_select`).
    ///
    /// # Safety
    /// `base` is the verified image.
    unsafe fn wheel_shown(base: usize) -> bool {
        const HASH: u32 = joaat(b"hud_quick_select");
        let Some(tbl) = t() else {
            return false;
        };
        // SAFETY: the HUD manager and its sorted table, each pointer checked before it is read through.
        unsafe {
            let mgr = ((base + tbl.ui_hud_mgr) as *const u64).read_unaligned();
            if !ptr_ok(mgr) {
                return false;
            }
            let entries = ((mgr + 0x20) as *const u64).read_unaligned();
            let count = ((mgr + 0x28) as *const u16).read_unaligned() as usize;
            if !(1..=4096).contains(&count) || !ptr_ok(entries) {
                return false;
            }
            let (mut lo, mut hi) = (0usize, count);
            while lo < hi {
                let mid = lo + (hi - lo) / 2;
                let entry = entries + (mid * 16) as u64;
                match (entry as *const u32).read_unaligned().cmp(&HASH) {
                    std::cmp::Ordering::Less => lo = mid + 1,
                    std::cmp::Ordering::Greater => hi = mid,
                    std::cmp::Ordering::Equal => {
                        let comp = ((entry + 8) as *const u64).read_unaligned();
                        if !ptr_ok(comp) {
                            return false;
                        }
                        let vtbl = (comp as *const u64).read_unaligned();
                        if !ptr_ok(vtbl)
                            || ((vtbl + 0x28) as *const u64).read_unaligned()
                                != (base + tbl.hud_std_state_vfn) as u64
                            || ((comp + 0x3a) as *const u8).read() != 2
                            || ((comp + 0x38) as *const u16).read_unaligned() != 0
                        {
                            return false;
                        }
                        let vis = ((comp + 0x34) as *const u32).read_unaligned();
                        return (vis & 2) != 0 || (vis & 1) == 0;
                    }
                }
            }
        }
        false
    }

    /// `WINMAC_HUD_LOG=1`: logs each HUD component the title starts or stops showing, by its name's hash (and the
    /// name, where it is one of a few guesses), to find which one the phone is.
    ///
    /// # Safety
    /// `base` is the verified image.
    unsafe fn log_hud(base: usize) {
        use std::sync::Mutex;
        static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        if !*ON.get_or_init(|| std::env::var("WINMAC_HUD_LOG").is_ok_and(|v| v.trim() == "1")) {
            return;
        }
        let Some(tbl) = t() else {
            return;
        };
        static SHOWN: Mutex<Vec<u32>> = Mutex::new(Vec::new());
        const GUESSES: &[&[u8]] = &[
            b"hud_quick_select", b"phone", b"cellphone", b"hud_phone", b"phone_camera", b"cellphone_camera",
            b"camera", b"hud_camera", b"phone_hud", b"smartphone",
        ];
        let mut now = Vec::new();
        // SAFETY: the HUD manager and its sorted table, each pointer checked before it is read through.
        unsafe {
            let mgr = ((base + tbl.ui_hud_mgr) as *const u64).read_unaligned();
            if !ptr_ok(mgr) {
                return;
            }
            let entries = ((mgr + 0x20) as *const u64).read_unaligned();
            let count = ((mgr + 0x28) as *const u16).read_unaligned() as usize;
            if !(1..=4096).contains(&count) || !ptr_ok(entries) {
                return;
            }
            for i in 0..count {
                let entry = entries + (i * 16) as u64;
                let hash = (entry as *const u32).read_unaligned();
                let comp = ((entry + 8) as *const u64).read_unaligned();
                if !ptr_ok(comp) {
                    continue;
                }
                let vtbl = (comp as *const u64).read_unaligned();
                if !ptr_ok(vtbl) || ((vtbl + 0x28) as *const u64).read_unaligned() != (base + tbl.hud_std_state_vfn) as u64 {
                    continue;
                }
                if ((comp + 0x3a) as *const u8).read() != 2 || ((comp + 0x38) as *const u16).read_unaligned() != 0 {
                    continue;
                }
                let vis = ((comp + 0x34) as *const u32).read_unaligned();
                if (vis & 2) != 0 || (vis & 1) == 0 {
                    now.push(hash);
                }
            }
        }
        let mut shown = SHOWN.lock().unwrap_or_else(|e| e.into_inner());
        let name = |h: u32| {
            GUESSES.iter().find(|g| joaat(g) == h).map_or(String::new(), |g| String::from_utf8_lossy(g).into_owned())
        };
        for &h in now.iter().filter(|h| !shown.contains(h)) {
            tracing::info!(hash = format_args!("{h:08x}"), name = %name(h), "controls: HUD component shown");
        }
        for &h in shown.iter().filter(|h| !now.contains(h)) {
            tracing::info!(hash = format_args!("{h:08x}"), name = %name(h), "controls: HUD component hidden");
        }
        *shown = now;
    }

    const fn joaat(name: &[u8]) -> u32 {
        let mut hash = 0u32;
        let mut i = 0;
        while i < name.len() {
            hash = hash.wrapping_add(name[i].to_ascii_lowercase() as u32);
            hash = hash.wrapping_add(hash << 10);
            hash ^= hash >> 6;
            i += 1;
        }
        hash = hash.wrapping_add(hash << 3);
        hash ^= hash >> 11;
        hash.wrapping_add(hash << 15)
    }

    /// The component `comp_id` of entity `ent_idx` in a component table.
    ///
    /// # Safety
    /// `map` and `pools` may be any values.
    unsafe fn component(
        ent_idx: usize,
        stride: usize,
        map: u64,
        pools: u64,
        comp_id: usize,
    ) -> Option<u64> {
        let tbl = t()?;
        if ent_idx == tbl.invalid_handle_idx as usize
            || !(1..=512).contains(&stride)
            || comp_id >= stride
            || !(map >= 0x1_0000 && (map >> 47) == 0 && (map & 1) == 0)
            || !ptr_ok(pools)
        {
            return None;
        }
        // SAFETY: pointer-shaped tables, the component below the stride.
        unsafe {
            let slot = (map as *const u16)
                .add(ent_idx * stride + comp_id)
                .read_unaligned();
            if slot == 0xffff {
                return None;
            }
            let pool = ((pools + (comp_id * 16) as u64) as *const u64).read_unaligned();
            let size = ((pools + (comp_id * 16 + 8) as u64) as *const u64).read_unaligned();
            if !ptr_ok(pool) || !(1..=0x4_0000).contains(&size) {
                return None;
            }
            let comp = pool.checked_add(u64::from(slot).checked_mul(size)?)?;
            ptr_ok(comp).then_some(comp)
        }
    }

    /// # Safety
    /// `base` is the verified image.
    unsafe fn ped_component(base: usize, handle: u32, comp_id: usize) -> Option<u64> {
        let tbl = t()?;
        if (handle & 0x003e_0000) != 0x0006_0000 {
            return None;
        }
        // SAFETY: `.data` globals of the image.
        unsafe {
            let stride = ((base + tbl.ped_comp_stride) as *const u32).read_unaligned() as usize;
            let map = ((base + tbl.ped_comp_map) as *const u64).read_unaligned();
            let pools = ((base + tbl.ped_comp_pools) as *const u64).read_unaligned();
            component(
                (handle & tbl.invalid_handle_idx) as usize,
                stride,
                map,
                pools,
                comp_id,
            )
        }
    }

    /// # Safety
    /// `base` is the verified image.
    unsafe fn ped_from_pool(base: usize, ped_ref: u32) -> Option<u64> {
        let tbl = t()?;
        let idx = ped_ref & tbl.invalid_handle_idx;
        if idx == tbl.invalid_handle_idx {
            return None;
        }
        // SAFETY: the ped pool (a `.data` global), its fields pointer-checked.
        unsafe {
            let mut pool = ((base + tbl.ped_pool) as *const u64).read_unaligned();
            if !ptr_ok(pool) {
                pool = ((base + tbl.entity_pool_ped) as *const u64).read_unaligned();
            }
            if !ptr_ok(pool) {
                return None;
            }
            let storage = (pool as *const u64).read_unaligned();
            let size = u64::from(((pool + 0x08) as *const u32).read_unaligned());
            let flags = ((pool + 0x28) as *const u64).read_unaligned();
            let mask = ((pool + 0x30) as *const u32).read_unaligned();
            if !ptr_ok(storage) || !ptr_ok(flags) || mask == 0 || !(1..=0x4_0000).contains(&size) {
                return None;
            }
            let flag = ((flags + u64::from(idx) * 4) as *const u32).read_unaligned();
            if (flag & mask) != mask || (flag & 0x07fe_0000) != (ped_ref & 0xfffe_0000) {
                return None;
            }
            let ped = storage.checked_add(u64::from(idx).checked_mul(size)?)?;
            (ptr_ok(ped) && ((ped + 0x30) as *const u8).read() == tbl.entity_type_ped).then_some(ped)
        }
    }

    /// The vehicle the local player is in.
    ///
    /// # Safety
    /// `base` is the verified image; `player` a checked pointer.
    unsafe fn vehicle_of(base: usize, player: u64) -> Option<u64> {
        let tbl = t()?;
        // SAFETY: the player checked a ped, then its vehicle components.
        unsafe {
            if ((player + 0x30) as *const u8).read() != tbl.entity_type_ped {
                return None;
            }
            let handle = ((player + 0x9c) as *const u32).read_unaligned();
            let is_vehicle =
                |veh: u64| ptr_ok(veh) && ((veh + 0x30) as *const u8).read() == tbl.entity_type_vehicle;
            if let Some(comp) = ped_component(base, handle, tbl.ped_comp_vehicle) {
                let veh = ((comp + 0x898) as *const u64).read_unaligned();
                if ((comp + 0x10) as *const u32).read_unaligned() & tbl.ped_in_vehicle_bit != 0
                    && is_vehicle(veh)
                {
                    return Some(veh);
                }
            }
            if let Some(comp) = ped_component(base, handle, tbl.ped_comp_veh_alt)
                && ((comp + 0xdb2) as *const u8).read() & 1 != 0
            {
                let veh = ((comp + 0xda0) as *const u64).read_unaligned();
                if is_vehicle(veh) {
                    return Some(veh);
                }
            }
            None
        }
    }

    /// # Safety
    /// `base` is the verified image; `veh` a checked vehicle.
    unsafe fn is_driver(base: usize, veh: u64, player: u64) -> bool {
        let Some(tbl) = t() else {
            return false;
        };
        // SAFETY: the vehicle's seat component from the registry, then its driver's ped.
        unsafe {
            let handle = ((veh + 0x9c) as *const u32).read_unaligned();
            if (handle & 0x003e_0000) != 0x0004_0000 {
                return false;
            }
            let reg = base
                + tbl.global_comp_registry
                + ((handle >> 17) & 0x1f) as usize * tbl.global_comp_reg_stride;
            let stride = ((reg + 0x14) as *const u32).read_unaligned() as usize;
            let comp_slot = ((reg + tbl.veh_seat_comp_slot_off) as *const u8).read() as usize;
            if comp_slot == 0xff {
                return false;
            }
            let map = ((reg + 0x20) as *const u64).read_unaligned();
            let pools = ((reg + 0x30) as *const u64).read_unaligned();
            let Some(seats) = component(
                (handle & tbl.invalid_handle_idx) as usize,
                stride,
                map,
                pools,
                comp_slot,
            ) else {
                return false;
            };
            let mgr = seats + 0x40;
            let driver = (mgr as *const u8).read() as usize;
            if driver > 0x0f {
                return false;
            }
            let ped = ((mgr + 0x44 + (driver * 4) as u64) as *const u32).read_unaligned();
            ped_from_pool(base, ped) == Some(player)
        }
    }

    /// Planes and helicopters keep the on-foot keys.
    ///
    /// # Safety
    /// `veh` is a checked vehicle.
    unsafe fn is_aircraft(veh: u64) -> bool {
        // SAFETY: the vehicle's model info, pointer-checked.
        unsafe {
            let info = ((veh + 0x20) as *const u64).read_unaligned();
            if !ptr_ok(info) || ((info + 0x99) as *const u8).read() & 0x07 != 5 {
                return false;
            }
            let kind = ((info + 0x1dc) as *const u32).read_unaligned();
            kind <= 6 && (0x62u32 >> kind) & 1 != 0
        }
    }

    /// The player at the controls of a vehicle: `Some(true)` an aircraft's.
    ///
    /// # Safety
    /// `base` is the verified image.
    unsafe fn seat(base: usize) -> Option<bool> {
        let tbl = t()?;
        // SAFETY: the local player, each pointer checked before it is read through.
        unsafe {
            let player = ((base + tbl.local_player) as *const u64).read_unaligned();
            if !ptr_ok(player) {
                return None;
            }
            let veh = vehicle_of(base, player)?;
            is_driver(base, veh, player).then(|| is_aircraft(veh))
        }
    }

    /// # Safety
    /// `base` is the verified image.
    unsafe fn unarmed(base: usize) -> bool {
        let Some(tbl) = t() else {
            return false;
        };
        // SAFETY: the local player's weapon component, pointer-checked.
        unsafe {
            let player = ((base + tbl.local_player) as *const u64).read_unaligned();
            if !ptr_ok(player) || ((player + 0x30) as *const u8).read() != tbl.entity_type_ped {
                return false;
            }
            let handle = ((player + 0x9c) as *const u32).read_unaligned();
            ped_component(base, handle, tbl.ped_comp_weapon).is_some_and(|comp| {
                ((comp + 0x1714) as *const u32).read_unaligned() == tbl.weapon_unarmed_hash
            })
        }
    }
}
