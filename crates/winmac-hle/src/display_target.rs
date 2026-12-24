//! Which display the game window goes on (`WINMAC_DISPLAY_FOLLOW`), and
//! when it moves: the player's preference, the displays macOS has now, and
//! their changes (a display plugged in or out, rearranged, asleep and awake,
//! a new resolution or refresh rate).
//!
//! The displays come from the Metal bridge (CoreGraphics and AppKit: each
//! display's UUID, name, whether it is built in or the primary one, and its
//! rectangle in Wine's desktop coordinates). A preference names a display by
//! its UUID, which macOS keeps for the same monitor across reconnections and
//! restarts, never by its place in the list.
//!
//! This file is the platform-free part: [`choose`] and the [`Follower`] that
//! waits for a change to settle before moving the window.
//! `modules::lifecycle` moves the window.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

/// A rectangle in Wine's desktop coordinates (the primary display's top left
/// is 0, 0; y grows down), right and bottom excluded.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Rect {
    pub fn width(&self) -> i32 {
        self.right - self.left
    }

    pub fn height(&self) -> i32 {
        self.bottom - self.top
    }

    pub fn is_empty(&self) -> bool {
        self.width() <= 0 || self.height() <= 0
    }

    pub fn center(&self) -> (i32, i32) {
        (self.left + self.width() / 2, self.top + self.height() / 2)
    }

    pub fn contains(&self, (x, y): (i32, i32)) -> bool {
        x >= self.left && x < self.right && y >= self.top && y < self.bottom
    }
}

/// One display as the bridge sees it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Screen {
    /// The display's UUID (CGDisplayCreateUUIDFromDisplayID), upper case.
    pub id: String,
    /// Its name (NSScreen.localizedName), e.g. "HP 24es" or "Built-in Retina Display".
    pub name: String,
    pub builtin: bool,
    /// The primary display: the one with the menu bar in System Settings' arrangement.
    pub main: bool,
    pub rect: Rect,
    /// Its refresh rate, and whether it varies (ProMotion, adaptive sync).
    pub hz: f64,
    pub variable: bool,
    /// Pixels per point.
    pub scale: f64,
}

impl Screen {
    pub fn describe(&self) -> String {
        format!(
            "{} ({}x{} at {}, {:.0} Hz{}, scale {:.0})",
            self.name,
            self.rect.width(),
            self.rect.height(),
            if self.builtin { "built in" } else if self.main { "primary" } else { "external" },
            self.hz,
            if self.variable { " variable" } else { "" },
            self.scale
        )
    }
}

/// Where the player wants the game.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Preference {
    /// An external display when there is one, else the built-in one.
    #[default]
    Auto,
    BuiltIn,
    /// The display with the menu bar.
    Primary,
    /// One display, by its UUID (upper case).
    Display(String),
}

impl Preference {
    /// `WINMAC_PREFERRED_DISPLAY`'s and `settings.ini`'s values: `auto`,
    /// `builtin`, `primary` or a display's UUID (optionally `id:<UUID>`).
    pub fn parse(text: &str) -> Option<Preference> {
        let t = text.trim();
        match t.to_ascii_lowercase().as_str() {
            "" => None,
            "auto" | "automatic" | "external" | "prefer-external" => Some(Preference::Auto),
            "builtin" | "built-in" | "internal" => Some(Preference::BuiltIn),
            "primary" | "main" => Some(Preference::Primary),
            _ => {
                let id = t.strip_prefix("id:").unwrap_or(t);
                is_uuid(id).then(|| Preference::Display(id.to_ascii_uppercase()))
            }
        }
    }

    /// The text `parse` reads back.
    pub fn token(&self) -> String {
        match self {
            Preference::Auto => "auto".to_owned(),
            Preference::BuiltIn => "builtin".to_owned(),
            Preference::Primary => "primary".to_owned(),
            Preference::Display(id) => id.clone(),
        }
    }

    pub fn describe(&self, screens: &[Screen]) -> String {
        match self {
            Preference::Auto => "Automatic (prefer external)".to_owned(),
            Preference::BuiltIn => "Built-in display".to_owned(),
            Preference::Primary => "Primary display".to_owned(),
            Preference::Display(id) => screens
                .iter()
                .find(|s| s.id.eq_ignore_ascii_case(id))
                .map_or_else(|| "a display not connected now".to_owned(), |s| s.name.clone()),
        }
    }
}

/// A CoreFoundation UUID string: 8-4-4-4-12 hex digits.
pub fn is_uuid(text: &str) -> bool {
    let groups: Vec<&str> = text.split('-').collect();
    groups.len() == 5
        && groups.iter().zip([8, 4, 4, 4, 12]).all(|(g, n)| g.len() == n && g.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// The display `preference` puts the game on, of `screens`. A named display
/// that is not connected, or no external display for [`Preference::Auto`],
/// falls back to the built-in display, then the primary one.
pub fn choose<'a>(preference: &Preference, screens: &'a [Screen]) -> Option<&'a Screen> {
    let usable = || screens.iter().filter(|s| !s.rect.is_empty());
    let builtin = || usable().find(|s| s.builtin);
    let main = || usable().find(|s| s.main);
    let fallback = || builtin().or_else(main).or_else(|| usable().next());
    match preference {
        Preference::Auto => {
            // Several external displays: the primary one if it is external, else the largest, then the leftmost.
            let externals = || usable().filter(|s| !s.builtin);
            externals()
                .find(|s| s.main)
                .or_else(|| {
                    externals().max_by(|a, b| {
                        let area = |s: &Screen| i64::from(s.rect.width()) * i64::from(s.rect.height());
                        area(a).cmp(&area(b)).then_with(|| b.rect.left.cmp(&a.rect.left)).then_with(|| b.id.cmp(&a.id))
                    })
                })
                .or_else(fallback)
        }
        Preference::BuiltIn => fallback(),
        Preference::Primary => main().or_else(fallback),
        Preference::Display(id) => usable().find(|s| s.id.eq_ignore_ascii_case(id)).or_else(fallback),
    }
}

/// How long the displays must stay the same before the window follows a
/// change: macOS reports a plug, a wake or a rearrangement in several steps.
pub const SETTLE_MS: u64 = 900;
/// How often the stand-in looks at the bridge's count of display changes.
pub const WATCH_MS: u32 = 500;

/// What [`Follower::look`] asks for.
#[derive(Clone, Debug, PartialEq)]
pub enum Move {
    /// The window is where it should be.
    Stay,
    /// Look again after this many milliseconds (a change is settling).
    Wait(u64),
    /// Put the window on this display.
    To(Screen),
}

/// Follows the displays: waits for a change to settle, then says where the
/// window goes. Moves only when the display chosen or its rectangle changed,
/// or when asked to ([`Follower::force`]: a new preference, a new mode).
#[derive(Clone, Debug, Default)]
pub struct Follower {
    /// The displays last seen, and since when they are the same.
    seen: Vec<Screen>,
    since: u64,
    /// The display the window was put on, and its rectangle then.
    placed: Option<(String, Rect)>,
    forced: bool,
}

impl Follower {
    /// The window goes where the preference says at the next look, even if
    /// it was put there before.
    pub fn force(&mut self) {
        self.forced = true;
    }

    /// The window was put on `screen` (at start-up, or by macOS).
    pub fn placed(&mut self, screen: &Screen) {
        self.placed = Some((screen.id.clone(), screen.rect));
    }

    /// The window was put on `screen` where the preference says: nothing is
    /// left to do for an earlier [`Follower::force`].
    pub fn settle(&mut self, screen: &Screen) {
        self.placed(screen);
        self.forced = false;
    }

    pub fn placed_id(&self) -> Option<&str> {
        self.placed.as_ref().map(|(id, _)| id.as_str())
    }

    /// The next step for `screens` (what the bridge says now) at `now` ms.
    pub fn look(&mut self, preference: &Preference, screens: &[Screen], now: u64) -> Move {
        if screens != self.seen.as_slice() {
            self.seen = screens.to_vec();
            self.since = now;
        }
        // No display at all: asleep or between two configurations.
        if screens.iter().all(|s| s.rect.is_empty()) {
            return Move::Wait(SETTLE_MS);
        }
        let Some(target) = choose(preference, screens) else {
            return Move::Stay;
        };
        // Already there: nothing to wait for (a later step of the same change is a change of its own).
        let same = self.placed.as_ref().is_some_and(|(id, rect)| *id == target.id && *rect == target.rect);
        if same && !self.forced {
            return Move::Stay;
        }
        let settled = now.saturating_sub(self.since);
        if settled < SETTLE_MS && !(self.forced && self.placed.is_none()) {
            return Move::Wait(SETTLE_MS - settled);
        }
        self.forced = false;
        self.placed(target);
        Move::To(target.clone())
    }
}

/// A display as the Metal bridge gives it.
#[cfg(windows)]
pub fn from_metal(m: winmac_gpu::MetalScreen) -> Screen {
    let (left, top, width, height) = m.rect;
    Screen {
        id: m.uuid.to_ascii_uppercase(),
        name: if m.name.trim().is_empty() { format!("Display {}", m.display_id) } else { m.name },
        builtin: m.builtin,
        main: m.main,
        rect: Rect { left, top, right: left.saturating_add(width.max(0)), bottom: top.saturating_add(height.max(0)) },
        hz: m.hz,
        variable: m.variable,
        scale: m.scale,
    }
}

/// The preference in effect, and the follower, for the stand-in's thread.
static PREFERENCE: Mutex<Option<Preference>> = Mutex::new(None);
static FOLLOWER: Mutex<Option<Follower>> = Mutex::new(None);
/// Set by a new preference; the stand-in's thread moves the window.
static PENDING: AtomicBool = AtomicBool::new(false);

/// Whether the window follows the preferred display (`WINMAC_DISPLAY_FOLLOW=1`, on in `play-main-mac.sh`).
pub fn enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        #[cfg(windows)]
        if !winmac_gpu::metal_on() || crate::modules::lifecycle::secondary_asked() {
            return false;
        }
        std::env::var("WINMAC_DISPLAY_FOLLOW").is_ok_and(|v| v.trim() == "1")
    })
}

/// The preference `WINMAC_PREFERRED_DISPLAY` gives (automatic when unset).
pub fn launch_preference() -> Preference {
    match std::env::var("WINMAC_PREFERRED_DISPLAY") {
        Ok(v) if !v.trim().is_empty() && !v.trim().eq_ignore_ascii_case("default") => {
            Preference::parse(&v).unwrap_or_else(|| {
                tracing::warn!(value = %v, "WINMAC_PREFERRED_DISPLAY: not auto, builtin, primary or a display UUID; auto");
                Preference::Auto
            })
        }
        _ => Preference::Auto,
    }
}

/// The preference in effect.
pub fn preference() -> Preference {
    PREFERENCE.lock().unwrap_or_else(|e| e.into_inner()).clone().unwrap_or_else(launch_preference)
}

/// A new preference (settings, launcher): the window moves to it.
pub fn set_preference(preference: Option<Preference>) {
    let preference = preference.unwrap_or_else(launch_preference);
    let changed = {
        let mut p = PREFERENCE.lock().unwrap_or_else(|e| e.into_inner());
        let changed = p.as_ref() != Some(&preference);
        *p = Some(preference.clone());
        changed
    };
    if changed {
        tracing::info!("display: preferred display {}", preference.token());
        with_follower(Follower::force);
        PENDING.store(true, Ordering::Release);
        crate::display_mode::wake_now();
    }
}

/// Takes the flag [`set_preference`] raised.
pub fn take_pending() -> bool {
    PENDING.swap(false, Ordering::AcqRel)
}

/// Runs `f` on the shared follower.
pub fn with_follower<R>(f: impl FnOnce(&mut Follower) -> R) -> R {
    let mut guard = FOLLOWER.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(Follower::default))
}

#[cfg(test)]
mod tests {
    use super::*;

    const HP: &str = "4A1B2C3D-0000-1111-2222-333344445555";
    const BUILTIN: &str = "10000000-0000-4000-8000-000000000001";
    const OTHER: &str = "0E0E0E0E-AAAA-BBBB-CCCC-DDDDEEEEFFFF";

    fn rect(left: i32, top: i32, width: i32, height: i32) -> Rect {
        Rect { left, top, right: left + width, bottom: top + height }
    }

    fn builtin(main: bool) -> Screen {
        Screen {
            id: BUILTIN.into(),
            name: "Built-in Retina Display".into(),
            builtin: true,
            main,
            rect: rect(0, 0, 1512, 982),
            hz: 120.0,
            variable: true,
            scale: 2.0,
        }
    }

    fn hp(main: bool) -> Screen {
        Screen {
            id: HP.into(),
            name: "HP 24es".into(),
            builtin: false,
            main,
            rect: if main { rect(0, 0, 1920, 1080) } else { rect(1512, -98, 1920, 1080) },
            hz: 60.0,
            variable: false,
            scale: 1.0,
        }
    }

    #[test]
    fn preferences_parse_and_round_trip() {
        assert_eq!(Preference::parse("auto"), Some(Preference::Auto));
        assert_eq!(Preference::parse(" Built-In "), Some(Preference::BuiltIn));
        assert_eq!(Preference::parse("primary"), Some(Preference::Primary));
        let lower = HP.to_ascii_lowercase();
        assert_eq!(Preference::parse(&lower), Some(Preference::Display(HP.into())), "UUIDs compare upper case");
        assert_eq!(Preference::parse(&format!("id:{HP}")), Some(Preference::Display(HP.into())));
        assert_eq!(Preference::parse("2"), None, "an index is never a display's name");
        assert_eq!(Preference::parse("HP 24es"), None);
        assert_eq!(Preference::parse(""), None);
        for p in [Preference::Auto, Preference::BuiltIn, Preference::Primary, Preference::Display(HP.into())] {
            assert_eq!(Preference::parse(&p.token()), Some(p));
        }
    }

    #[test]
    fn automatic_prefers_an_external_display() {
        let both = [builtin(true), hp(false)];
        assert_eq!(choose(&Preference::Auto, &both).unwrap().id, HP);
        // Whichever is primary, and whichever comes first.
        let both = [hp(true), builtin(false)];
        assert_eq!(choose(&Preference::Auto, &both).unwrap().id, HP);
        // Only the built-in one.
        assert_eq!(choose(&Preference::Auto, &[builtin(true)]).unwrap().id, BUILTIN);
        // Only the external one (lid closed).
        assert_eq!(choose(&Preference::Auto, &[hp(true)]).unwrap().id, HP);
        assert!(choose(&Preference::Auto, &[]).is_none());
    }

    #[test]
    fn automatic_with_two_externals_is_stable() {
        let mut big = hp(false);
        big.id = OTHER.into();
        big.name = "LG UltraFine".into();
        big.rect = rect(-2560, 0, 2560, 1440);
        let screens = [builtin(true), hp(false), big.clone()];
        assert_eq!(choose(&Preference::Auto, &screens).unwrap().id, OTHER, "the largest");
        let mut reordered = screens.clone();
        reordered.reverse();
        assert_eq!(choose(&Preference::Auto, &reordered).unwrap().id, OTHER, "not the list's order");
        // An external primary display wins over a larger one.
        let screens = [builtin(false), hp(true), big];
        assert_eq!(choose(&Preference::Auto, &screens).unwrap().id, HP);
    }

    #[test]
    fn built_in_primary_and_named_displays() {
        let both = [builtin(false), hp(true)];
        assert_eq!(choose(&Preference::BuiltIn, &both).unwrap().id, BUILTIN);
        assert_eq!(choose(&Preference::Primary, &both).unwrap().id, HP);
        assert_eq!(choose(&Preference::Display(HP.into()), &both).unwrap().id, HP);
        assert_eq!(choose(&Preference::Display(BUILTIN.to_ascii_lowercase()), &both).unwrap().id, BUILTIN);
        // Built-in wanted, lid closed: the external display.
        assert_eq!(choose(&Preference::BuiltIn, &[hp(true)]).unwrap().id, HP);
    }

    #[test]
    fn a_named_display_not_connected_falls_back_to_the_built_in_one() {
        let only = [builtin(true)];
        assert_eq!(choose(&Preference::Display(HP.into()), &only).unwrap().id, BUILTIN);
        assert_eq!(choose(&Preference::Display(HP.into()), &[]).map(|s| s.id.clone()), None);
    }

    #[test]
    fn identity_is_the_uuid_not_the_position() {
        // The same HP after a rearrangement (moved to the left, now listed first).
        let mut moved = hp(false);
        moved.rect = rect(-1920, 0, 1920, 1080);
        let screens = [moved.clone(), builtin(true)];
        assert_eq!(choose(&Preference::Display(HP.into()), &screens).unwrap().rect, moved.rect);
    }

    #[test]
    fn launch_goes_to_the_preferred_display_at_once() {
        let mut f = Follower::default();
        f.force();
        let both = [builtin(true), hp(false)];
        assert_eq!(f.look(&Preference::Auto, &both, 0), Move::To(hp(false)), "no settling at start-up");
        assert_eq!(f.look(&Preference::Auto, &both, 10), Move::Stay);
        assert_eq!(f.placed_id(), Some(HP));
    }

    #[test]
    fn disconnection_moves_to_the_built_in_display_and_reconnection_back() {
        let mut f = Follower::default();
        f.placed(&hp(false));
        let both = [builtin(true), hp(false)];
        assert_eq!(f.look(&Preference::Auto, &both, 0), Move::Stay, "already on the HP");
        // Unplugged.
        let only = [builtin(true)];
        assert_eq!(f.look(&Preference::Auto, &only, 5_000), Move::Wait(SETTLE_MS));
        assert_eq!(f.look(&Preference::Auto, &only, 5_400), Move::Wait(SETTLE_MS - 400));
        assert_eq!(f.look(&Preference::Auto, &only, 5_000 + SETTLE_MS), Move::To(builtin(true)));
        assert_eq!(f.look(&Preference::Auto, &only, 7_000), Move::Stay);
        // Plugged back in: macOS reports it in steps (a first rectangle, then the arranged one).
        let mut early = hp(false);
        early.rect = rect(1512, 0, 1920, 1080);
        assert_eq!(f.look(&Preference::Auto, &[builtin(true), early], 9_000), Move::Wait(SETTLE_MS));
        assert_eq!(f.look(&Preference::Auto, &both, 9_300), Move::Wait(SETTLE_MS));
        assert_eq!(f.look(&Preference::Auto, &both, 9_300 + SETTLE_MS), Move::To(hp(false)));
        assert_eq!(f.placed_id(), Some(HP));
    }

    #[test]
    fn a_built_in_preference_ignores_external_displays_coming_and_going() {
        let mut f = Follower::default();
        f.placed(&builtin(true));
        let both = [builtin(true), hp(false)];
        f.look(&Preference::BuiltIn, &both, 0);
        assert_eq!(f.look(&Preference::BuiltIn, &both, SETTLE_MS), Move::Stay);
        f.look(&Preference::BuiltIn, &[builtin(true)], 2_000);
        assert_eq!(f.look(&Preference::BuiltIn, &[builtin(true)], 2_000 + SETTLE_MS), Move::Stay);
    }

    #[test]
    fn sleep_with_no_display_waits() {
        let mut f = Follower::default();
        f.placed(&hp(false));
        assert_eq!(f.look(&Preference::Auto, &[], 0), Move::Wait(SETTLE_MS));
        assert_eq!(f.look(&Preference::Auto, &[], 60_000), Move::Wait(SETTLE_MS), "never moves with nothing to move to");
        let mut asleep = hp(false);
        asleep.rect = Rect::default();
        assert_eq!(f.look(&Preference::Auto, &[asleep], 61_000), Move::Wait(SETTLE_MS));
        // Awake again, as before: nothing to do.
        let both = [builtin(true), hp(false)];
        f.look(&Preference::Auto, &both, 62_000);
        assert_eq!(f.look(&Preference::Auto, &both, 62_000 + SETTLE_MS), Move::Stay);
    }

    #[test]
    fn a_resolution_or_arrangement_change_covers_the_new_rectangle() {
        let mut f = Follower::default();
        f.placed(&hp(false));
        let mut scaled = hp(false);
        scaled.rect = rect(1512, 0, 1680, 945);
        let screens = [builtin(true), scaled.clone()];
        f.look(&Preference::Auto, &screens, 0);
        assert_eq!(f.look(&Preference::Auto, &screens, SETTLE_MS), Move::To(scaled));
        // A refresh rate change alone keeps the rectangle: the window stays.
        let mut faster = hp(false);
        faster.rect = rect(1512, 0, 1680, 945);
        faster.hz = 75.0;
        let screens = [builtin(true), faster];
        f.look(&Preference::Auto, &screens, 5_000);
        assert_eq!(f.look(&Preference::Auto, &screens, 5_000 + SETTLE_MS), Move::Stay);
    }

    #[test]
    fn a_new_preference_moves_even_when_nothing_else_changed() {
        let mut f = Follower::default();
        f.placed(&hp(false));
        let both = [builtin(true), hp(false)];
        f.look(&Preference::Auto, &both, 0);
        assert_eq!(f.look(&Preference::Auto, &both, SETTLE_MS), Move::Stay);
        f.force();
        assert_eq!(f.look(&Preference::BuiltIn, &both, SETTLE_MS + 1), Move::To(builtin(true)));
        f.force();
        assert_eq!(f.look(&Preference::Auto, &both, SETTLE_MS + 2), Move::To(hp(false)));
    }

    #[test]
    fn uuids_are_checked() {
        assert!(is_uuid(HP));
        assert!(is_uuid(&BUILTIN.to_ascii_lowercase()));
        assert!(!is_uuid("4A1B2C3D00001111222233334444555"));
        assert!(!is_uuid("4A1B2C3D-0000-1111-2222-33334444555G"));
    }
}
