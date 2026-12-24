//! The window's display mode: windowed, borderless fullscreen or macOS's own
//! (native) fullscreen. The player's window is WinMac's stand-in
//! (`modules::lifecycle`), so the mode is the stand-in's.
//!
//! Each mode uses what Wine's Mac driver already supports:
//! - **Borderless**: the stand-in becomes a `WS_POPUP` window covering its
//!   monitor. winemac.drv treats a window that covers a screen as
//!   fullscreen (`updateFullscreen`) and, while the app is active, lifts it
//!   above the menu bar and the Dock; the Metal bridge also asks AppKit to
//!   hide both while the app is active. The windowed placement is put back
//!   on the way out.
//! - **Native**: winemac.drv offers macOS's full screen (the green button,
//!   Control-Command-F, Window > Enter Full Screen) only to a resizable
//!   window with a title bar (`adjustFullScreenBehavior`). A console title's
//!   window is not resizable, which is why those controls did nothing; the
//!   stand-in is made resizable ([`native_capable_style`]) and the bridge
//!   toggles AppKit's full screen.
//!
//! Neither mode changes what the title renders: the window's size reaches
//! only the bridge's drawable, and the picture is fitted into it (the
//! present pass), so the render and output sizes stay what they were.
//!
//! This file is the platform-free part: the modes, the styles, and the
//! [`Controller`] that decides each step. `modules::lifecycle` carries the
//! steps out on the stand-in's thread.

use std::sync::Mutex;
use std::sync::atomic::{AtomicU8, Ordering};

/// The window styles used here (winuser.h), so the platform-free part
/// builds and tests everywhere; the Windows build checks them below.
mod wm {
    pub const WS_OVERLAPPED: u32 = 0;
    pub const WS_POPUP: u32 = 0x8000_0000;
    pub const WS_MINIMIZE: u32 = 0x2000_0000;
    pub const WS_VISIBLE: u32 = 0x1000_0000;
    pub const WS_CLIPCHILDREN: u32 = 0x0200_0000;
    pub const WS_MAXIMIZE: u32 = 0x0100_0000;
    pub const WS_CAPTION: u32 = 0x00C0_0000;
    pub const WS_BORDER: u32 = 0x0080_0000;
    pub const WS_DLGFRAME: u32 = 0x0040_0000;
    pub const WS_SYSMENU: u32 = 0x0008_0000;
    pub const WS_THICKFRAME: u32 = 0x0004_0000;
    pub const WS_MINIMIZEBOX: u32 = 0x0002_0000;
    pub const WS_MAXIMIZEBOX: u32 = 0x0001_0000;
    pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF_0000;
    pub const WS_EX_DLGMODALFRAME: u32 = 0x0000_0001;
    pub const WS_EX_WINDOWEDGE: u32 = 0x0000_0100;
    pub const WS_EX_CLIENTEDGE: u32 = 0x0000_0200;
    pub const WS_EX_STATICEDGE: u32 = 0x0002_0000;
    pub const WS_EX_APPWINDOW: u32 = 0x0004_0000;
}

#[cfg(windows)]
const _: () = {
    use windows_sys::Win32::UI::WindowsAndMessaging as w;
    assert!(wm::WS_OVERLAPPED == w::WS_OVERLAPPED && wm::WS_POPUP == w::WS_POPUP);
    assert!(wm::WS_MINIMIZE == w::WS_MINIMIZE && wm::WS_VISIBLE == w::WS_VISIBLE);
    assert!(wm::WS_CLIPCHILDREN == w::WS_CLIPCHILDREN && wm::WS_MAXIMIZE == w::WS_MAXIMIZE);
    assert!(wm::WS_CAPTION == w::WS_CAPTION && wm::WS_BORDER == w::WS_BORDER);
    assert!(wm::WS_DLGFRAME == w::WS_DLGFRAME && wm::WS_SYSMENU == w::WS_SYSMENU);
    assert!(wm::WS_THICKFRAME == w::WS_THICKFRAME && wm::WS_MINIMIZEBOX == w::WS_MINIMIZEBOX);
    assert!(wm::WS_MAXIMIZEBOX == w::WS_MAXIMIZEBOX && wm::WS_OVERLAPPEDWINDOW == w::WS_OVERLAPPEDWINDOW);
    assert!(wm::WS_EX_DLGMODALFRAME == w::WS_EX_DLGMODALFRAME && wm::WS_EX_WINDOWEDGE == w::WS_EX_WINDOWEDGE);
    assert!(wm::WS_EX_CLIENTEDGE == w::WS_EX_CLIENTEDGE && wm::WS_EX_STATICEDGE == w::WS_EX_STATICEDGE);
    assert!(wm::WS_EX_APPWINDOW == w::WS_EX_APPWINDOW);
};

/// A display mode.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum Mode {
    #[default]
    Windowed = 0,
    Borderless = 1,
    Native = 2,
}

impl Mode {
    /// The mode a settings value stands for (`settings::options`).
    pub fn from_value(value: f64) -> Option<Mode> {
        match value as i64 {
            0 => Some(Mode::Windowed),
            1 => Some(Mode::Borderless),
            2 => Some(Mode::Native),
            _ => None,
        }
    }

    /// `WINMAC_DISPLAY_MODE`'s values.
    pub fn parse(text: &str) -> Option<Mode> {
        match text.trim().to_ascii_lowercase().as_str() {
            "windowed" | "window" | "0" | "off" => Some(Mode::Windowed),
            "borderless" | "fullscreen" | "1" | "on" => Some(Mode::Borderless),
            "native" | "2" | "macos" => Some(Mode::Native),
            _ => None,
        }
    }

    pub fn is_fullscreen(self) -> bool {
        self != Mode::Windowed
    }

    pub fn name(self) -> &'static str {
        match self {
            Mode::Windowed => "windowed",
            Mode::Borderless => "borderless fullscreen",
            Mode::Native => "native fullscreen",
        }
    }

    fn from_u8(v: u8) -> Mode {
        match v {
            1 => Mode::Borderless,
            2 => Mode::Native,
            _ => Mode::Windowed,
        }
    }
}

/// The mode the toggle key goes to from `current`: windowed from either
/// fullscreen, else `preferred` (the fullscreen mode used last), else
/// borderless.
pub fn toggled(current: Mode, preferred: Mode) -> Mode {
    if current.is_fullscreen() {
        Mode::Windowed
    } else if preferred.is_fullscreen() {
        preferred
    } else {
        Mode::Borderless
    }
}

/// The frame bits a borderless window drops.
const FRAME: u32 = wm::WS_CAPTION
    | wm::WS_THICKFRAME
    | wm::WS_SYSMENU
    | wm::WS_MINIMIZEBOX
    | wm::WS_MAXIMIZEBOX
    | wm::WS_BORDER
    | wm::WS_DLGFRAME
    | wm::WS_MAXIMIZE
    | wm::WS_MINIMIZE;
const EX_FRAME: u32 =
    wm::WS_EX_DLGMODALFRAME | wm::WS_EX_WINDOWEDGE | wm::WS_EX_CLIENTEDGE | wm::WS_EX_STATICEDGE;

/// `style` with no title bar or border: a popup, which winemac.drv shows
/// with no frame.
pub fn borderless_style(style: u32) -> u32 {
    (style & !FRAME) | wm::WS_POPUP
}

pub fn borderless_ex_style(ex_style: u32) -> u32 {
    ex_style & !EX_FRAME
}

/// `style` as winemac.drv needs it to offer macOS's full screen: resizable
/// (`WS_THICKFRAME`), with a zoom button. Only a window with a title bar
/// gets it; a popup stays as it is.
pub fn native_capable_style(style: u32) -> u32 {
    if style & wm::WS_CAPTION == wm::WS_CAPTION && style & wm::WS_POPUP == 0 {
        style | wm::WS_THICKFRAME | wm::WS_MAXIMIZEBOX
    } else {
        style
    }
}

/// What AppKit says of the stand-in's window (the bridge's display entry).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Host {
    /// The bridge has seen the window (its Metal layer is in), or cannot
    /// say anything more (`capable` false).
    pub known: bool,
    /// The window is in macOS's full screen.
    pub native: bool,
    /// A full-screen transition is running.
    pub busy: bool,
    /// macOS would put the window in full screen.
    pub capable: bool,
}

/// What [`Controller::next`] asks for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    /// Nothing to do: the window is in the wanted mode.
    Idle,
    /// Keep the windowed placement and cover the window's monitor.
    Borderless,
    /// Put the windowed placement back.
    Windowed,
    /// Ask AppKit to enter (true) or leave (false) its full screen, then
    /// ask again after a short wait.
    Native(bool),
    /// Ask again after this many milliseconds.
    Wait(u32),
    /// Put the window on the display `crate::display_target` chooses, in the
    /// mode it is in (borderless: cover it; windowed: move there). Native
    /// fullscreen leaves first and enters again there.
    Relocate,
}

/// How often to look again while AppKit moves the window.
pub const POLL_MS: u32 = 150;
/// How long AppKit gets to enter or leave its full screen.
const NATIVE_TIMEOUT_MS: u64 = 3_000;
/// Tries at entering native fullscreen before borderless stands in.
const NATIVE_TRIES: u8 = 2;
/// How long native fullscreen waits for the bridge to see the window
/// before borderless stands in.
const HOST_TIMEOUT_MS: u64 = 60_000;

/// Decides each step from the mode wanted and what the window is in.
#[derive(Clone, Debug, Default)]
pub struct Controller {
    wanted: Mode,
    applied: Mode,
    /// A native transition asked: enter or leave, when, which try.
    asked: Option<(bool, u64, u8)>,
    /// Since when native fullscreen waits for the bridge.
    waiting_since: Option<u64>,
    /// The mode macOS's own controls or a refusal put the window in, not
    /// yet said.
    changed: Option<Mode>,
    /// The window is to move to another display ([`Controller::relocate`]).
    relocate: bool,
}

impl Controller {
    pub fn want(&mut self, mode: Mode) {
        self.wanted = mode;
    }

    pub fn wanted(&self) -> Mode {
        self.wanted
    }

    /// The mode the window is in.
    pub fn applied(&self) -> Mode {
        self.applied
    }

    /// A mode the window went to without being asked here (macOS's own
    /// controls, or a fallback), once.
    pub fn take_change(&mut self) -> Option<Mode> {
        self.changed.take()
    }

    /// The window is to go to another display: at the next step in windowed
    /// and borderless, after leaving macOS's full screen in native (which is
    /// then entered again on the new display).
    pub fn relocate(&mut self) {
        self.relocate = true;
    }

    pub fn relocating(&self) -> bool {
        self.relocate
    }

    fn ask_native(&mut self, enter: bool, now: u64, tries: u8) -> Step {
        self.asked = Some((enter, now, tries));
        Step::Native(enter)
    }

    fn fall_back(&mut self) -> Step {
        self.wanted = Mode::Borderless;
        self.changed = Some(Mode::Borderless);
        self.waiting_since = None;
        if self.applied == Mode::Windowed {
            self.applied = Mode::Borderless;
            Step::Borderless
        } else {
            Step::Idle
        }
    }

    /// The next step, `now` in milliseconds.
    pub fn next(&mut self, host: Host, now: u64) -> Step {
        if host.busy {
            return Step::Wait(POLL_MS);
        }
        if host.known {
            if let Some((enter, since, tries)) = self.asked {
                if host.native == enter {
                    self.asked = None;
                    self.applied = if enter { Mode::Native } else { Mode::Windowed };
                } else if now.saturating_sub(since) < NATIVE_TIMEOUT_MS {
                    return Step::Wait(POLL_MS);
                } else if !enter || tries < NATIVE_TRIES {
                    return self.ask_native(enter, now, tries + 1);
                } else {
                    tracing::warn!("display: macOS did not enter full screen; borderless instead");
                    self.asked = None;
                    return self.fall_back();
                }
            } else if host.native && self.applied != Mode::Native {
                // The green button, Control-Command-F or the Window menu.
                self.applied = Mode::Native;
                self.wanted = Mode::Native;
                self.changed = Some(Mode::Native);
            } else if !host.native && self.applied == Mode::Native {
                self.applied = Mode::Windowed;
                self.wanted = Mode::Windowed;
                self.changed = Some(Mode::Windowed);
            }
        }
        if self.relocate && self.asked.is_none() {
            match self.applied {
                // AppKit's full screen keeps its display: leave it, move, and enter again (still wanted).
                Mode::Native => return self.ask_native(false, now, 1),
                // Moved in the mode it is in; a native start or return enters on the new display after.
                Mode::Windowed | Mode::Borderless if self.wanted == self.applied || self.wanted == Mode::Native => {
                    self.relocate = false;
                    return Step::Relocate;
                }
                // Another mode is on its way: that step puts the window on the chosen display itself.
                _ => self.relocate = false,
            }
        }
        if self.wanted == self.applied {
            self.waiting_since = None;
            return Step::Idle;
        }
        match (self.applied, self.wanted) {
            (Mode::Native, _) => self.ask_native(false, now, 1),
            // Through windowed, which puts the placement back first.
            (Mode::Borderless, _) => {
                self.applied = Mode::Windowed;
                Step::Windowed
            }
            (Mode::Windowed, Mode::Borderless) => {
                self.applied = Mode::Borderless;
                Step::Borderless
            }
            (Mode::Windowed, _) => {
                if !host.known {
                    let since = *self.waiting_since.get_or_insert(now);
                    if now.saturating_sub(since) < HOST_TIMEOUT_MS {
                        return Step::Wait(POLL_MS * 2);
                    }
                    tracing::warn!("display: the Metal window never answered; borderless instead of native");
                    return self.fall_back();
                }
                self.waiting_since = None;
                if !host.capable {
                    tracing::warn!("display: macOS full screen is not offered for this window; borderless instead");
                    return self.fall_back();
                }
                self.ask_native(true, now, 1)
            }
        }
    }
}

static CONTROLLER: Mutex<Option<Controller>> = Mutex::new(None);
/// The fullscreen mode used last, for the toggle key.
static PREFERRED: AtomicU8 = AtomicU8::new(Mode::Borderless as u8);
/// Wakes the stand-in's thread to carry the steps out (`lifecycle`).
static WAKE: Mutex<Option<fn()>> = Mutex::new(None);

/// Runs `f` on the shared controller.
pub fn with<R>(f: impl FnOnce(&mut Controller) -> R) -> R {
    let mut guard = CONTROLLER.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(Controller::default))
}

/// Asks for `mode`; the stand-in moves to it at once if it is shown, else
/// when it first is.
pub fn request(mode: Mode) {
    if mode.is_fullscreen() {
        PREFERRED.store(mode as u8, Ordering::Relaxed);
    }
    let changed = with(|c| {
        let was = c.wanted();
        c.want(mode);
        was != mode
    });
    if changed {
        tracing::info!("display: {} asked", mode.name());
    }
    wake();
}

/// The mode the window is in.
pub fn current() -> Mode {
    with(|c| c.applied())
}

/// The mode asked for.
pub fn wanted() -> Mode {
    with(|c| c.wanted())
}

/// The mode the toggle key goes to now.
pub fn toggle_target() -> Mode {
    toggled(wanted(), Mode::from_u8(PREFERRED.load(Ordering::Relaxed)))
}

/// Sets what wakes the stand-in's thread, and wakes it.
pub fn set_wake(f: fn()) {
    *WAKE.lock().unwrap_or_else(|e| e.into_inner()) = Some(f);
    wake();
}

/// Wakes the stand-in's thread (a new preferred display), if it is shown.
pub fn wake_now() {
    wake();
}

fn wake() {
    let f = *WAKE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(f) = f {
        f();
    }
}

/// The mode `WINMAC_DISPLAY_MODE` asks for (windowed if unset).
pub fn launch_mode() -> Mode {
    match std::env::var("WINMAC_DISPLAY_MODE") {
        Ok(v) if !v.trim().is_empty() => Mode::parse(&v).unwrap_or_else(|| {
            tracing::warn!(value = %v, "WINMAC_DISPLAY_MODE: not windowed, borderless or native; windowed");
            Mode::Windowed
        }),
        _ => Mode::Windowed,
    }
}

/// Whether the stand-in is made resizable, so that macOS offers its own
/// full screen (`WINMAC_WINDOW_RESIZABLE=0` keeps the title's style; native
/// fullscreen then falls back to borderless).
pub fn resizable() -> bool {
    std::env::var("WINMAC_WINDOW_RESIZABLE").map_or(true, |v| v.trim() != "0")
}

#[cfg(test)]
mod tests {
    use super::*;

    const KNOWN: Host = Host { known: true, native: false, busy: false, capable: true };
    const NATIVE: Host = Host { native: true, ..KNOWN };

    #[test]
    fn parses_values_and_settings_numbers() {
        assert_eq!(Mode::parse("Borderless"), Some(Mode::Borderless));
        assert_eq!(Mode::parse(" native "), Some(Mode::Native));
        assert_eq!(Mode::parse("windowed"), Some(Mode::Windowed));
        assert_eq!(Mode::parse("fullscreen"), Some(Mode::Borderless));
        assert_eq!(Mode::parse("2"), Some(Mode::Native));
        assert_eq!(Mode::parse("exclusive"), None);
        assert_eq!(Mode::from_value(0.0), Some(Mode::Windowed));
        assert_eq!(Mode::from_value(1.0), Some(Mode::Borderless));
        assert_eq!(Mode::from_value(2.0), Some(Mode::Native));
        assert_eq!(Mode::from_value(3.0), None);
    }

    #[test]
    fn toggle_goes_to_the_last_fullscreen_and_back() {
        assert_eq!(toggled(Mode::Windowed, Mode::Windowed), Mode::Borderless);
        assert_eq!(toggled(Mode::Windowed, Mode::Native), Mode::Native);
        assert_eq!(toggled(Mode::Windowed, Mode::Borderless), Mode::Borderless);
        assert_eq!(toggled(Mode::Borderless, Mode::Native), Mode::Windowed);
        assert_eq!(toggled(Mode::Native, Mode::Borderless), Mode::Windowed);
    }

    #[test]
    fn borderless_style_drops_the_frame() {
        let windowed = wm::WS_OVERLAPPEDWINDOW | wm::WS_VISIBLE | wm::WS_CLIPCHILDREN;
        let popup = borderless_style(windowed);
        assert_eq!(popup & wm::WS_CAPTION, 0);
        assert_eq!(popup & wm::WS_THICKFRAME, 0);
        assert_eq!(popup & wm::WS_SYSMENU, 0);
        assert_ne!(popup & wm::WS_POPUP, 0);
        assert_ne!(popup & wm::WS_VISIBLE, 0, "visibility is kept");
        assert_ne!(popup & wm::WS_CLIPCHILDREN, 0);
        let ex = borderless_ex_style(wm::WS_EX_WINDOWEDGE | wm::WS_EX_APPWINDOW);
        assert_eq!(ex, wm::WS_EX_APPWINDOW);
    }

    #[test]
    fn native_capable_style_adds_resize_only_to_titled_windows() {
        let fixed = wm::WS_OVERLAPPED | wm::WS_CAPTION | wm::WS_SYSMENU | wm::WS_MINIMIZEBOX;
        let capable = native_capable_style(fixed);
        assert_ne!(capable & wm::WS_THICKFRAME, 0);
        assert_ne!(capable & wm::WS_MAXIMIZEBOX, 0);
        assert_eq!(capable & fixed, fixed);
        assert_eq!(native_capable_style(wm::WS_POPUP), wm::WS_POPUP);
        assert_eq!(native_capable_style(wm::WS_OVERLAPPEDWINDOW), wm::WS_OVERLAPPEDWINDOW);
    }

    #[test]
    fn startup_modes_apply_at_the_first_wake() {
        // Windowed (the default): nothing to do at start-up.
        let mut c = Controller::default();
        c.want(Mode::Windowed);
        assert_eq!(c.next(Host::default(), 0), Step::Idle);
        // A saved borderless start: the window, as made, is covered at once;
        // it needs nothing from the Metal layer, which comes later.
        let mut c = Controller::default();
        c.want(Mode::Borderless);
        assert_eq!(c.next(Host::default(), 0), Step::Borderless);
        assert_eq!(c.next(Host::default(), 1), Step::Idle);
        assert_eq!(c.applied(), Mode::Borderless);
        // A saved native start waits for the layer's window, then enters.
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(Host::default(), 0), Step::Wait(POLL_MS * 2));
        assert_eq!(c.next(Host { busy: true, ..Host::default() }, 100), Step::Wait(POLL_MS));
        assert_eq!(c.next(KNOWN, 400), Step::Native(true));
        assert_eq!(c.next(NATIVE, 1200), Step::Idle);
        assert_eq!(c.applied(), Mode::Native);
        assert_eq!(c.take_change(), None);
    }

    #[test]
    fn windowed_borderless_and_back() {
        let mut c = Controller::default();
        assert_eq!(c.next(Host::default(), 0), Step::Idle);
        c.want(Mode::Borderless);
        assert_eq!(c.next(Host::default(), 0), Step::Borderless, "borderless needs no bridge");
        assert_eq!(c.applied(), Mode::Borderless);
        assert_eq!(c.next(Host::default(), 1), Step::Idle);
        c.want(Mode::Windowed);
        assert_eq!(c.next(Host::default(), 2), Step::Windowed);
        assert_eq!(c.next(Host::default(), 3), Step::Idle);
        assert_eq!(c.take_change(), None);
    }

    #[test]
    fn borderless_to_native_restores_the_window_first() {
        let mut c = Controller::default();
        c.want(Mode::Borderless);
        c.next(KNOWN, 0);
        c.want(Mode::Native);
        assert_eq!(c.next(KNOWN, 10), Step::Windowed);
        assert_eq!(c.next(KNOWN, 11), Step::Native(true));
        assert_eq!(c.next(KNOWN, 100), Step::Wait(POLL_MS), "AppKit has not moved yet");
        assert_eq!(c.next(Host { busy: true, ..KNOWN }, 200), Step::Wait(POLL_MS));
        assert_eq!(c.next(NATIVE, 900), Step::Idle);
        assert_eq!(c.applied(), Mode::Native);
    }

    #[test]
    fn native_to_borderless_leaves_full_screen_first() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(KNOWN, 0), Step::Native(true));
        assert_eq!(c.next(NATIVE, 800), Step::Idle);
        c.want(Mode::Borderless);
        assert_eq!(c.next(NATIVE, 1000), Step::Native(false));
        assert_eq!(c.next(NATIVE, 1100), Step::Wait(POLL_MS));
        assert_eq!(c.next(KNOWN, 1800), Step::Borderless);
        assert_eq!(c.applied(), Mode::Borderless);
        assert_eq!(c.take_change(), None, "asked for, not a change from outside");
    }

    #[test]
    fn native_waits_for_the_bridge_then_falls_back() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(Host::default(), 0), Step::Wait(POLL_MS * 2));
        assert_eq!(c.next(Host::default(), 30_000), Step::Wait(POLL_MS * 2));
        assert_eq!(c.next(KNOWN, 30_100), Step::Native(true), "the layer came in time");

        let mut late = Controller::default();
        late.want(Mode::Native);
        late.next(Host::default(), 0);
        assert_eq!(late.next(Host::default(), HOST_TIMEOUT_MS), Step::Borderless);
        assert_eq!(late.take_change(), Some(Mode::Borderless));
    }

    #[test]
    fn native_without_macos_support_is_borderless() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        let refused = Host { capable: false, ..KNOWN };
        assert_eq!(c.next(refused, 0), Step::Borderless);
        assert_eq!(c.wanted(), Mode::Borderless);
        assert_eq!(c.take_change(), Some(Mode::Borderless));
        assert_eq!(c.next(refused, 1), Step::Idle);
    }

    #[test]
    fn native_retries_once_then_falls_back() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(KNOWN, 0), Step::Native(true));
        assert_eq!(c.next(KNOWN, NATIVE_TIMEOUT_MS), Step::Native(true), "second try");
        assert_eq!(c.next(KNOWN, 2 * NATIVE_TIMEOUT_MS), Step::Borderless);
        assert_eq!(c.applied(), Mode::Borderless);
    }

    #[test]
    fn macos_controls_are_followed_not_fought() {
        let mut c = Controller::default();
        // The green button while windowed.
        assert_eq!(c.next(NATIVE, 0), Step::Idle);
        assert_eq!(c.applied(), Mode::Native);
        assert_eq!(c.wanted(), Mode::Native);
        assert_eq!(c.take_change(), Some(Mode::Native));
        // Control-Command-F out again.
        assert_eq!(c.next(KNOWN, 10), Step::Idle);
        assert_eq!(c.applied(), Mode::Windowed);
        assert_eq!(c.take_change(), Some(Mode::Windowed));
    }

    #[test]
    fn relocation_in_windowed_and_borderless_is_one_step() {
        let mut c = Controller::default();
        c.relocate();
        assert_eq!(c.next(Host::default(), 0), Step::Relocate, "windowed: moved as it is");
        assert_eq!(c.next(Host::default(), 1), Step::Idle);
        c.want(Mode::Borderless);
        assert_eq!(c.next(Host::default(), 2), Step::Borderless);
        c.relocate();
        assert_eq!(c.next(Host::default(), 3), Step::Relocate, "borderless covers the new display");
        assert_eq!(c.next(Host::default(), 4), Step::Idle);
        assert_eq!(c.applied(), Mode::Borderless);
        assert_eq!(c.take_change(), None);
    }

    #[test]
    fn relocation_in_native_leaves_moves_and_enters_again() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(KNOWN, 0), Step::Native(true));
        assert_eq!(c.next(NATIVE, 800), Step::Idle);
        c.relocate();
        assert_eq!(c.next(NATIVE, 1000), Step::Native(false));
        assert_eq!(c.next(Host { busy: true, ..NATIVE }, 1100), Step::Wait(POLL_MS));
        assert_eq!(c.next(KNOWN, 1800), Step::Relocate, "moved while windowed");
        assert_eq!(c.next(KNOWN, 1801), Step::Native(true), "full screen again, on the new display");
        assert_eq!(c.next(NATIVE, 2600), Step::Idle);
        assert_eq!(c.applied(), Mode::Native);
        assert_eq!(c.wanted(), Mode::Native, "the player's mode is kept");
        assert_eq!(c.take_change(), None, "not a change from outside");
    }

    #[test]
    fn relocation_during_a_mode_change_is_left_to_that_change() {
        let mut c = Controller::default();
        c.want(Mode::Borderless);
        c.relocate();
        assert_eq!(c.next(Host::default(), 0), Step::Borderless, "covers the chosen display as it enters");
        assert!(!c.relocating());
        assert_eq!(c.next(Host::default(), 1), Step::Idle);
        // Leaving borderless for windowed while a move is asked: windowed comes back where it was.
        c.want(Mode::Windowed);
        c.relocate();
        assert_eq!(c.next(Host::default(), 2), Step::Windowed);
        assert_eq!(c.next(Host::default(), 3), Step::Idle);
    }

    #[test]
    fn a_request_during_a_transition_waits_for_it() {
        let mut c = Controller::default();
        c.want(Mode::Native);
        assert_eq!(c.next(KNOWN, 0), Step::Native(true));
        // Toggled back while AppKit animates in.
        c.want(Mode::Windowed);
        assert_eq!(c.next(Host { busy: true, ..KNOWN }, 100), Step::Wait(POLL_MS));
        assert_eq!(c.next(NATIVE, 700), Step::Native(false));
        assert_eq!(c.next(KNOWN, 1400), Step::Idle);
        assert_eq!(c.applied(), Mode::Windowed);
    }
}
