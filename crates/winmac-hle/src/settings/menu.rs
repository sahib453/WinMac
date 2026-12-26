//! The settings menu over the game: toggled with F10, driven by a pad's
//! d-pad or left stick, A and B and the shoulders, or by the keyboard's
//! arrows, Enter, Escape, Tab and the page keys (`crate::modules::gameinput`
//! gives the buttons held at each of its polls). While it is open, and
//! on the closing poll, the title gets neutral input. GameInput filters
//! individual held controls after that. Drawn by `winmac_gpu::overlay`.
//!
//! mac: a pad's View and Menu buttons together toggle it too
//! (`crate::modules::gameinput`).

use std::time::{Duration, Instant};

use super::options::{Page, Target, When};
use winmac_gpu::overlay::{self, Band, Panel, Row, Span, Tone};

use super::{Pick, State, file, save_choice, state};

/// The menu's actions, as bits of what is held.
pub const UP: u32 = 1;
pub const DOWN: u32 = 2;
pub const LEFT: u32 = 4;
pub const RIGHT: u32 = 8;
pub const CONFIRM: u32 = 0x10;
pub const BACK: u32 = 0x20;
pub const PREV_PAGE: u32 = 0x40;
pub const NEXT_PAGE: u32 = 0x80;
pub const TOGGLE: u32 = 0x100;
/// Opens or closes the in-game Mod Menu directly (`F4` when `WINMAC_TRAINER=1`).
pub const TOGGLE_MODS: u32 = 0x200;

const DIRECTIONS: u32 = UP | DOWN | LEFT | RIGHT;
/// A direction held repeats after this, then this often.
const REPEAT_AFTER: Duration = Duration::from_millis(350);
const REPEAT_EVERY: Duration = Duration::from_millis(90);

const COLUMNS: u16 = 76;
/// Options shown at once; the list scrolls past them.
const VISIBLE: usize = 14;
const LABEL_AT: u16 = 2;
// DualSense has longer values (including the inherited value) and shorter labels.
fn value_at(page: Page) -> u16 {
    if page == Page::DualSense { 26 } else { 34 }
}
const WHEN_AT: u16 = 60;
/// Rows of the selected option's description.
const ABOUT_ROWS: usize = 2;
/// Rows of when its change takes effect.
const EFFECT_ROWS: usize = 2;

#[derive(Default)]
pub(super) struct Menu {
    open: bool,
    page: usize,
    dualsense: bool,
    usb: winmac_gpu::dualsense::UsbStatus,
    speaker: u32,
    /// Per page: the option the cursor is on and the first one shown (on the keys page, the first line shown).
    cursor: [usize; ALL_PAGES],
    top: [usize; ALL_PAGES],
    /// While a value is being chosen: its index in the option's picks
    /// (0 the default).
    edit: Option<usize>,
    /// What was held at the last poll.
    held: u32,
    /// The direction repeating and when it repeats next.
    repeat: Option<(u32, Instant)>,
    /// A line for the next panel (a refused change).
    note: Option<String>,
    /// The Keys page's bindings, read when the menu opens; empty outside the PC layout (the page is a list then).
    binds: Vec<crate::modules::gameinput::KeyBinding>,
    /// Waiting for the key or mouse button to bind to the selected action.
    capture: bool,
    /// The keys and mouse buttons down at the last poll, and those pressed since the one before.
    raw: Vec<u8>,
    fresh: Vec<u8>,
    /// True when showing the in-game Mod Menu (`F4`, or tabbed to `[Mods]` from `F10`).
    mods_view: bool,
    /// True when showing the scrollable `[NPCs]` Character & Wildlife Browser tab.
    npcs_view: bool,
    /// True when showing the scrollable `[Clothes]` Modular Wardrobe Editor tab.
    clothes_view: bool,
    /// Cursor row inside the `[Mods]` tab.
    mod_cursor: usize,
    /// Active category index inside `[NPCs]` (`0..NpcCategory::ALL.len()`).
    npc_cat: usize,
    /// Selected row inside the filtered `[NPCs]` list.
    npc_cursor: usize,
    /// First visible row inside the filtered `[NPCs]` list.
    npc_top: usize,
    /// Loaded character & wildlife roster (`ped_roster.tsv` + `npc_catalog.csv`).
    npc_roster: Vec<crate::trainer::NpcRosterEntry>,
    /// Active category index inside `[Clothes]` (`0..ClothingCategory::ALL.len()`).
    cloth_cat: usize,
    /// Selected row inside the filtered `[Clothes]` list.
    cloth_cursor: usize,
    /// First visible row inside the filtered `[Clothes]` list.
    cloth_top: usize,
    /// Loaded modular clothing catalog (`clothing_items.tsv`).
    cloth_catalog: Vec<crate::trainer::ClothingEntry>,
    /// Seed incremented on each Randomize Full Outfit press.
    cloth_rng: u64,
}

// Every per-page array is sized by this list (the cursor and the first row shown), so a page added here has its slots.
// The read-only keys tab keeps a stable index across hotplug.
const PAGES: [Option<Page>; 4] = [Some(Page::Picture), Some(Page::Controls), None, Some(Page::DualSense)];

impl Menu {
    fn pages(&self) -> &'static [Option<Page>] {
        if self.dualsense { &PAGES } else { &PAGES[..3] }
    }

    fn route(&mut self, dualsense: bool) {
        self.dualsense = dualsense;
        if self.page >= self.pages().len() {
            self.page = 0;
            self.edit = None;
            self.repeat = None;
            self.note = None;
        }
    }
}
const ALL_PAGES: usize = PAGES.len();
const KEYS_PAGE: usize = 2;

/// The line every page shows under its own: the title's own menus would undo or fight what WinMac sets.
const DONT_TOUCH: &str = "Please do not touch any graphics or control settings in the game's menus.";

/// The keys page: each key (the keyboard and mouse keymap's defaults, `controls.ini` changes them) and what it does.
const KEY_LINES: &[(&str, &str)] = &[
    ("W A S D", "move; in a car W / S gas and brake, A / D steer"),
    ("Mouse", "look and aim; in a car the camera"),
    ("Left mouse", "shoot; with fists: punch, smash a window (as B)"),
    ("Right mouse", "aim"),
    ("Space", "jump; in a car the handbrake"),
    ("B", "melee, climb, smash a window"),
    ("Shift", "sprint"),
    ("Ctrl", "crouch / reload on foot"),
    ("F", "get in or out of a vehicle"),
    ("E", "interact (the d-pad's right)"),
    ("Q / Mouse 5", "take cover"),
    ("Tab / 1-9", "weapon wheel"),
    ("Scroll wheel", "next or last weapon"),
    ("C / Middle mouse", "look behind"),
    ("X / Caps Lock", "both sticks in (the prompts' Shift + C)"),
    ("V, held", "hotwire; + mouse: turn right stick (break-in)"),
    ("M", "the map"),
    ("Up arrow", "the phone"),
    ("Arrows", "the d-pad's other ways"),
    ("G", "walk"),
    ("N in a car", "horn"),
    ("O, held", "half pressure on the triggers (safe dials, minigames)"),
    ("H", "headlights"),
    ("Z / Q in a car", "radio wheel"),
    ("Arrows in a car", "navigate the phone while WASD drives"),
    ("Alt, held", "the mouse moves the right stick"),
    ("Esc", "pause; back in menus and on the map"),
    ("Backspace", "pad B in play, on the phone, in menus and on the map"),
    ("Enter", "confirm"),
    ("Map: left drag", "move the map; a click picks"),
    ("Map: right click", "set the waypoint"),
    ("Map: scroll", "zoom in and out"),
    ("F4", "Mod Menu (God Mode, NPC switcher, Clothes)"),
    ("F10", "this menu"),
];
const XBOX_KEYS: &[(&str, &str)] = &[
    ("W A S D", "left stick, hold Left Alt to walk"),
    ("Mouse / I J K L", "right stick"),
    ("Left / right click", "RT / LT"),
    ("Shift / Enter", "A"),
    ("R / Backspace", "B"),
    ("Space / F", "X / Y"),
    ("Tab / Q or E", "LB / RB"),
    ("Scroll up / down", "LB / RB"),
    ("Left Ctrl / C", "left stick click"),
    ("Z / Middle mouse", "right stick click"),
    ("Arrows", "D-pad"),
    ("V / Esc or P", "View / Menu"),
    ("F8 / Option+Esc", "release mouse"),
    ("F10", "this menu"),
];

/// The Keys page's name for an action (the title's Default scheme, as the launcher's editor).
fn action_label(action: &str) -> String {
    let known = match action {
        "sprint" => "Jump (A)",
        "jump" => "Melee / climb (X)",
        "crouch" => "Sprint (L3)",
        "reload" => "Crouch / reload (B)",
        "confirm" => "Confirm (A)",
        "cancel" => "Back / cancel (B)",
        "enter_vehicle" => "Enter / exit vehicle (Y)",
        "interact" => "Interact (d-pad right)",
        "focus" => "Both sticks in",
        "spin" => "Hotwire (held)",
        "shoot_key" => "Shoot",
        "aim_key" => "Aim",
        "right_stick_mouse" => "Mouse as right stick",
        "soft_trigger" => "Half trigger pressure",
        "look_behind" => "Look behind (R3)",
        "cover" => "Cover (RB)",
        "weapon_wheel" => "Weapon wheel (LB)",
        "view" => "Map / view",
        "menu" => "Pause / back",
        _ => {
            let words = action.replace('_', " ");
            let mut chars = words.chars();
            return chars.next().map_or_else(String::new, |c| c.to_uppercase().chain(chars).collect());
        }
    };
    known.to_owned()
}

/// The keys of a binding as the page shows them.
fn keys_text(keys: &str) -> String {
    if keys.eq_ignore_ascii_case("none") { "unbound".into() } else { keys.to_owned() }
}

/// The keys and mouse buttons down at this poll (`crate::modules::gameinput`, before [`input`]), for the key editor.
pub fn raw_keys(down: &[u8]) {
    let mut guard = state();
    let Some(s) = guard.as_mut() else { return };
    let fresh: Vec<u8> = down.iter().copied().filter(|vk| !s.menu.raw.contains(vk)).collect();
    s.menu.fresh = fresh;
    s.menu.raw.clear();
    s.menu.raw.extend_from_slice(down);
}

/// Binds the Keys page's selected action to `keys` (`None`: its default), with a line saying so.
fn bind_selected(s: &mut State, keys: Option<&str>) {
    let at = s.menu.cursor[KEYS_PAGE].min(s.menu.binds.len().saturating_sub(1));
    let Some(bind) = s.menu.binds.get(at).cloned() else { return };
    let label = action_label(bind.action);
    s.menu.note = Some(match crate::modules::gameinput::set_key_binding(bind.action, keys) {
        Ok(()) => {
            let now = keys.unwrap_or(bind.default);
            format!("{label}: {}. In use when you close this menu.", keys_text(&now.to_ascii_uppercase()))
        }
        Err(e) => format!("{label} not changed: controls.ini not written ({e})."),
    });
    s.menu.binds = crate::modules::gameinput::key_bindings().unwrap_or_default();
}

/// The Keys page edits bindings (the PC layout) rather than listing keys.
fn keys_editable(s: &State) -> bool {
    !s.menu.binds.is_empty()
}

fn key_lines() -> &'static [(&'static str, &'static str)] {
    if crate::modules::gameinput::xbox_layout() { XBOX_KEYS } else { KEY_LINES }
}

const KEY_WHAT_AT: u16 = 22;

/// A page's name in the menu's title row.
fn page_name(page: usize) -> &'static str {
    match PAGES[page] {
        Some(Page::Picture) => "Picture",
        Some(Page::Controls) => "Controls",
        Some(Page::DualSense) => "DualSense",
        None => "Keys",
    }
}

/// The title row's tabs: each page's name, the one shown in brackets, from `column` on.
fn tabs(pages: &[Option<Page>], page: usize) -> Vec<(u16, String, bool)> {
    let mut texts: Vec<(String, bool)> = (0..pages.len())
        .map(|i| if i == page { (format!("[{}]", page_name(i)), true) } else { (format!(" {} ", page_name(i)), false) })
        .collect();
    if crate::trainer::enabled() {
        texts.push((" Mods ".into(), false));
    }
    // Right-aligned in the panel; each tab takes its text and 2 columns.
    let width: u16 = texts.iter().map(|(t, _)| t.len() as u16 + 2).sum();
    let mut column = COLUMNS.saturating_sub(width).max(12);
    texts
        .into_iter()
        .map(|(text, on)| {
            let at = column;
            column += text.len() as u16 + 2;
            (at, text, on)
        })
        .collect()
}

/// The options of page `page`, by index into the state's.
fn on_page(s: &State, page: usize) -> Vec<usize> {
    use winmac_gpu::dualsense::{Control, Observer};
    (0..s.opts.len())
        .filter(|&i| Some(s.opts[i].def.page) == PAGES[page])
        .filter(|&i| {
            match s.opts[i].def.target {
                super::Target::DualSense(Control::Limiter) => Observer::Limiter.ready(),
                super::Target::TestSpeaker
                | super::Target::DualSense(Control::Speaker | Control::Scanner | Control::SpeakerLevel) => Observer::Speaker.ready(),
                _ => true,
            }
        })
        .collect()
}

/// Where `pick` stands in an option's picks: the default first.
fn index(pick: Pick) -> usize {
    pick.map_or(0, |i| i + 1)
}

fn pick(index: usize) -> Pick {
    index.checked_sub(1)
}

/// Consume the opening, open and closing polls. Do not wait on analog drift.
pub fn input(held: u32) -> bool {
    let mut guard = state();
    let Some(s) = guard.as_mut() else {
        return false;
    };
    // mac: no backend draws the panel in this run (`super::load`).
    if !s.drawn {
        return false;
    }
    poll(s, held, winmac_gpu::dualsense::available())
}

fn poll(s: &mut State, held: u32, dualsense: bool) -> bool {
    let pressed = held & !s.menu.held;
    s.menu.held = held;
    if s.menu.dualsense != dualsense {
        s.menu.route(dualsense);
        if s.menu.open {
            // A button from the replacement pad must not confirm an edit.
            show(s);
            return true;
        }
    }
    let fresh = std::mem::take(&mut s.menu.fresh);
    if pressed & TOGGLE_MODS != 0 && crate::trainer::enabled() {
        if s.menu.open && (s.menu.mods_view || s.menu.npcs_view || s.menu.clothes_view) {
            close(s);
        } else {
            s.menu.open = true;
            open_mods_tab(s);
            show(s);
        }
        return true;
    }
    if pressed & TOGGLE != 0 {
        if s.menu.open && !s.menu.mods_view && !s.menu.npcs_view && !s.menu.clothes_view {
            close(s);
        } else {
            s.menu.open = true;
            s.menu.mods_view = false;
            s.menu.npcs_view = false;
            s.menu.clothes_view = false;
            s.menu.binds = crate::modules::gameinput::key_bindings().unwrap_or_default();
            show(s);
        }
        return true;
    }
    if !s.menu.open {
        return false;
    }
    if s.menu.capture {
        // The first key or button pressed after Enter binds; Esc (or a pad's B) cancels. F10 is the menu's.
        if let Some(name) = fresh
            .iter()
            .filter(|vk| !matches!(vk, 0x1B | 0x79))
            .find_map(|&vk| crate::modules::gameinput::key_name(vk))
        {
            s.menu.capture = false;
            bind_selected(s, Some(name));
            show(s);
        } else if pressed & BACK != 0 {
            s.menu.capture = false;
            s.menu.note = None;
            show(s);
        }
        s.menu.repeat = None;
        return true;
    }
    if s.menu.page == KEYS_PAGE && keys_editable(s) {
        // Backspace puts the selected action back to its default; Delete unbinds it.
        if fresh.contains(&0x08) {
            bind_selected(s, None);
            show(s);
            return true;
        }
        if fresh.contains(&0x2E) {
            bind_selected(s, Some("NONE"));
            show(s);
            return true;
        }
    }
    let now = Instant::now();
    let mut act = pressed;
    match s.menu.repeat {
        _ if pressed & DIRECTIONS != 0 => {
            let d = pressed & DIRECTIONS;
            s.menu.repeat = Some((d & d.wrapping_neg(), now + REPEAT_AFTER));
        }
        Some((d, _)) if held & d == 0 => s.menu.repeat = None,
        Some((d, at)) if now >= at => {
            act |= d;
            s.menu.repeat = Some((d, now + REPEAT_EVERY));
        }
        _ => {}
    }
    if act != 0 {
        act_on(s, act);
    }
    // Audio device discovery completes asynchronously after applying a
    // choice. Refresh the status even if the user hasn't moved the cursor.
    if s.menu.open {
        let usb = winmac_gpu::dualsense::usb_status();
        let speaker = winmac_gpu::dualsense::speaker_status();
        if act != 0
            || s.menu.mods_view
            || s.menu.npcs_view
            || s.menu.clothes_view
            || (PAGES[s.menu.page] == Some(Page::DualSense) && (usb != s.menu.usb || speaker != s.menu.speaker))
        {
            if speaker != s.menu.speaker {
                s.menu.note = None;
            }
            s.menu.speaker = speaker;
            s.menu.usb = usb;
            show(s);
        }
    }
    true
}

fn close(s: &mut State) {
    s.menu.open = false;
    s.menu.mods_view = false;
    s.menu.npcs_view = false;
    s.menu.clothes_view = false;
    s.menu.capture = false;
    s.menu.edit = None;
    s.menu.repeat = None;
    s.menu.note = None;
    overlay::hide();
}

// Keep the saved strength intact if driving support was disabled or could
// not start for this build. Only an installed observer can apply live edits.
fn inactive(target: Target) -> bool {
    use winmac_gpu::dualsense::{Control, Observer};
    target == Target::DualSense(Control::Resistance) && !Observer::Vehicle.ready()
}

fn act_on(s: &mut State, act: u32) {
    if s.menu.clothes_view {
        act_on_clothes(s, act);
        return;
    }
    if s.menu.npcs_view {
        act_on_npcs(s, act);
        return;
    }
    if s.menu.mods_view {
        act_on_mods(s, act);
        return;
    }
    let page = s.menu.page;
    let mods_tab = crate::trainer::enabled();
    if page == KEYS_PAGE && keys_editable(s) {
        let n = s.menu.binds.len();
        let at = s.menu.cursor[page].min(n - 1);
        s.menu.note = None;
        if act & UP != 0 {
            s.menu.cursor[page] = (at + n - 1) % n;
        } else if act & DOWN != 0 {
            s.menu.cursor[page] = (at + 1) % n;
        } else if act & (LEFT | PREV_PAGE) != 0 {
            s.menu.page = page - 1;
        } else if act & (RIGHT | NEXT_PAGE) != 0 {
            let count = s.menu.pages().len();
            if mods_tab && page + 1 == count {
                open_mods_tab(s);
                return;
            }
            s.menu.page = (page + 1) % count;
        } else if act & CONFIRM != 0 {
            s.menu.capture = true;
        } else if act & BACK != 0 {
            close(s);
            return;
        }
        let at = s.menu.cursor[page];
        let top = &mut s.menu.top[page];
        if at < *top {
            *top = at;
        } else if at >= *top + VISIBLE {
            *top = at + 1 - VISIBLE;
        }
        return;
    }
    if page == KEYS_PAGE {
        let last_top = key_lines().len().saturating_sub(VISIBLE);
        let top = &mut s.menu.top[page];
        if act & UP != 0 {
            *top = top.saturating_sub(1);
        } else if act & DOWN != 0 {
            *top = (*top + 1).min(last_top);
        } else if act & (LEFT | PREV_PAGE) != 0 {
            s.menu.page = page - 1;
        } else if act & (RIGHT | NEXT_PAGE) != 0 {
            let count = s.menu.pages().len();
            if mods_tab && page + 1 == count {
                open_mods_tab(s);
                return;
            }
            s.menu.page = (page + 1) % count;
        } else if act & BACK != 0 {
            close(s);
        }
        return;
    }
    let list = on_page(s, page);
    let at = s.menu.cursor[page].min(list.len().saturating_sub(1));
    let Some(&o) = list.get(at) else { return };
    s.menu.note = None;
    if let Some(e) = s.menu.edit {
        let n = s.opts[o].def.choices.len() + 1;
        if act & (UP | LEFT) != 0 {
            s.menu.edit = Some((e + n - 1) % n);
        } else if act & (DOWN | RIGHT) != 0 {
            s.menu.edit = Some((e + 1) % n);
        } else if act & CONFIRM != 0 {
            s.menu.edit = None;
            change(s, o, pick(e));
        } else if act & BACK != 0 {
            s.menu.edit = None;
        }
        return;
    }
    if act & UP != 0 {
        s.menu.cursor[page] = (at + list.len() - 1) % list.len();
    } else if act & DOWN != 0 {
        s.menu.cursor[page] = (at + 1) % list.len();
    } else if act & (LEFT | PREV_PAGE) != 0 {
        let count = s.menu.pages().len();
        if mods_tab && page == 0 {
            open_clothes_tab(s);
            return;
        }
        s.menu.page = (page + count - 1) % count;
    } else if act & (RIGHT | NEXT_PAGE) != 0 {
        let count = s.menu.pages().len();
        if mods_tab && page + 1 == count {
            open_mods_tab(s);
            return;
        }
        s.menu.page = (page + 1) % count;
    } else if act & CONFIRM != 0 {
        if inactive(s.opts[o].def.target) {
            return;
        }
        if s.opts[o].def.target == Target::TestSpeaker {
            if winmac_gpu::dualsense::test_speaker() {
                s.menu.note = Some("Test started. Listen for two rising notes on the controller.".into());
            } else if winmac_gpu::dualsense::speaker_status() == 4 {
                s.menu.note = Some("Speaker busy. Wait a moment and try again.".into());
            }
        } else {
            s.menu.edit = Some(index(s.opts[o].wanted));
        }
    } else if act & BACK != 0 {
        close(s);
        return;
    }
    // The cursor's row stays in view.
    let page = s.menu.page;
    if page == KEYS_PAGE {
        return;
    }
    let at = s.menu.cursor[page];
    let top = &mut s.menu.top[page];
    if at < *top {
        *top = at;
    } else if at >= *top + VISIBLE {
        *top = at + 1 - VISIBLE;
    }
}

/// The file's value of option `o` becomes `to`: written to the file and
/// given to the layer at once.
pub(super) fn change(s: &mut State, o: usize, to: Pick) {
    let opt = &mut s.opts[o];
    if opt.wanted == to {
        return;
    }
    let (was, def) = (opt.text(opt.wanted), opt.def);
    opt.wanted = to;
    let text = to.map_or("default", |i| def.choices[i].text);
    let saved = match save_choice(&s.path, &mut s.file, def, text) {
        Ok(()) => format!("written to {}", s.path.display()),
        Err(e) => format!("not written to {} ({e})", s.path.display()),
    };
    super::ours(def.target, to.map(|i| def.choices[i].value));
    println!("settings       menu: {} {} -> {}, at once; {saved}", def.key, was, s.opts[o].text(to));
}

/// Words of `text` in lines of at most `width` characters.
fn wrap(text: &str, width: usize) -> Vec<String> {
    let mut lines = vec![String::new()];
    for word in text.split_whitespace() {
        let line = lines.last_mut().expect("one line at least");
        if !line.is_empty() && line.len() + 1 + word.len() > width {
            lines.push(word.to_owned());
        } else {
            if !line.is_empty() {
                line.push(' ');
            }
            line.push_str(word);
        }
    }
    lines
}

fn span(column: u16, text: impl Into<String>, tone: Tone) -> Span {
    Span {
        column,
        text: text.into(),
        tone,
    }
}

fn row(band: Band, spans: Vec<Span>) -> Row {
    Row { band, spans }
}

fn rule() -> Row {
    row(Band::Rule, Vec::new())
}

fn when_text(when: When) -> (&'static str, Tone) {
    match when {
        When::Now => ("now", Tone::Now),
        When::NextLaunch => ("next run", Tone::Later),
    }
}

fn dualsense_heading(usb: winmac_gpu::dualsense::UsbStatus, temporary_volume: bool) -> (&'static str, Tone) {
    if usb != winmac_gpu::dualsense::UsbStatus::SilentOutput {
        ("Native DualSense feedback. Changes take effect at once.", Tone::Dim)
    } else if temporary_volume {
        ("USB silent. Check controller mute, volume and headphone jack.", Tone::Later)
    } else {
        ("USB silent. Check Temporary USB volume in the launcher.", Tone::Later)
    }
}

/// The panel for the menu as it stands, shown from the next present.
fn show(s: &State) {
    if s.menu.clothes_view {
        show_clothes(s);
        return;
    }
    if s.menu.npcs_view {
        show_npcs(s);
        return;
    }
    if s.menu.mods_view {
        show_mods(s);
        return;
    }
    let page = s.menu.page;
    let list = on_page(s, page);
    let at = s.menu.cursor[page].min(list.len().saturating_sub(1));
    let top = s.menu.top[page];
    let mut rows = Vec::new();
    let mut title = vec![span(1, "Settings", Tone::Heading)];
    for (column, text, on) in tabs(s.menu.pages(), page) {
        title.push(span(column, text, if on { Tone::Value } else { Tone::Dim }));
    }
    rows.push(row(Band::Title, title));
    let (about_page, tone) = match PAGES[page] {
        Some(Page::Picture) => ("The native Metal backend's picture; changes take effect at once.", Tone::Dim),
        Some(Page::Controls) => ("The mouse; changes take effect at once.", Tone::Dim),
        Some(Page::DualSense) => dualsense_heading(
            s.menu.usb,
            std::env::var("WINMAC_DUALSENSE_USB_VOLUME").as_deref() == Ok("1"),
        ),
        None if keys_editable(s) => ("Your keys. Enter rebinds; a change works when you close this menu.", Tone::Dim),
        None => ("Default keys; controls.ini in the save folder changes them.", Tone::Dim),
    };
    let count = if page == KEYS_PAGE && keys_editable(s) {
        format!("{}/{}", at.min(s.menu.binds.len() - 1) + 1, s.menu.binds.len())
    } else if page == KEYS_PAGE {
        format!("{}/{}", (top + VISIBLE).min(key_lines().len()), key_lines().len())
    } else {
        format!("{}/{}", at + 1, list.len())
    };
    rows.push(row(Band::Plain, vec![span(1, about_page, tone), span(WHEN_AT + 6, count, Tone::Dim)]));
    rows.push(row(Band::Plain, vec![span(1, DONT_TOUCH, Tone::Later)]));
    rows.push(rule());
    if page == KEYS_PAGE && keys_editable(s) {
        show_bindings(s, rows);
        return;
    }
    if page == KEYS_PAGE {
        for slot in 0..VISIBLE {
            let spans = key_lines().get(top + slot).map_or_else(Vec::new, |(key, what)| {
                vec![span(LABEL_AT, *key, Tone::Value), span(KEY_WHAT_AT, *what, Tone::Text)]
            });
            rows.push(row(Band::Plain, spans));
        }
        rows.push(rule());
        for _ in 0..ABOUT_ROWS + EFFECT_ROWS + 1 {
            rows.push(row(Band::Plain, Vec::new()));
        }
        rows.push(rule());
        rows.push(row(Band::Plain, vec![span(1, "Up/Down scroll   Left/Right page   B/Esc close   F10 hide", Tone::Dim)]));
        overlay::show(Panel { columns: COLUMNS, rows });
        return;
    }
    for slot in 0..VISIBLE {
        let Some(&o) = list.get(top + slot) else {
            rows.push(row(Band::Plain, Vec::new()));
            continue;
        };
        let opt = &s.opts[o];
        let selected = top + slot == at;
        let label_tone = if selected { Tone::Heading } else { Tone::Text };
        let mut spans = vec![span(LABEL_AT, opt.def.label, label_tone)];
        if inactive(opt.def.target) {
            spans.push(span(value_at(opt.def.page), "inactive", Tone::Dim));
            spans.push(span(WHEN_AT, "launcher", Tone::Later));
            rows.push(row(if selected { Band::Selected } else { Band::Plain }, spans));
            continue;
        }
        let value = match s.menu.edit.filter(|_| selected) {
            Some(e) => format!("< {} >", opt.text(pick(e))),
            None => opt.text(opt.wanted),
        };
        spans.push(span(value_at(opt.def.page), value, Tone::Value));
        let (w, t) = when_text(opt.def.when);
        spans.push(span(WHEN_AT, w, t));
        rows.push(row(
            if selected {
                Band::Selected
            } else {
                Band::Plain
            },
            spans,
        ));
    }
    rows.push(rule());
    let selected = list.get(at).map(|&o| &s.opts[o]);
    let mut about = selected.map_or_else(Vec::new, |o| wrap(o.def.about, (COLUMNS - 2) as usize));
    about.resize(ABOUT_ROWS, String::new());
    for line in about.into_iter().take(ABOUT_ROWS) {
        rows.push(row(Band::Plain, vec![span(1, line, Tone::Text)]));
    }
    let (effect, effect_tone, state_line) = match selected {
        Some(o) if inactive(o.def.target) => (super::ours_status(o.def.target), Tone::Later, String::new()),
        Some(o) => (file::when(o.def.when), Tone::Now, super::ours_status(o.def.target)),
        None => (String::new(), Tone::Dim, String::new()),
    };
    let mut effect = wrap(&effect, (COLUMNS - 2) as usize);
    effect.resize(EFFECT_ROWS, String::new());
    for line in effect.into_iter().take(EFFECT_ROWS) {
        rows.push(row(Band::Plain, vec![span(1, line, effect_tone)]));
    }
    let line = s.menu.note.clone().unwrap_or(state_line);
    rows.push(row(Band::Plain, vec![span(1, line, Tone::Later)]));
    rows.push(rule());
    let hints = if PAGES[page] == Some(Page::DualSense) && s.menu.edit.is_some() {
        "Left/Right choose   Cross/Enter set   Circle/Esc cancel"
    } else if selected.is_some_and(|o| inactive(o.def.target)) {
        "Up/Down move   L1/R1 page   Circle/Esc close"
    } else if PAGES[page] == Some(Page::DualSense) {
        "Up/Down move   L1/R1 page   Cross/Enter change   Circle/Esc close"
    } else if s.menu.edit.is_some() {
        "Left/Right choose   A/Enter set   B/Esc cancel"
    } else {
        "Up/Down move   Left/Right page   A/Enter change   B/Esc close   F10 hide"
    };
    rows.push(row(Band::Plain, vec![span(1, hints, Tone::Dim)]));
    overlay::show(Panel {
        columns: COLUMNS,
        rows,
    });
}

/// The Keys page as an editor: each action, its keys, and "yours" where the player set them.
fn show_bindings(s: &State, mut rows: Vec<Row>) {
    let binds = &s.menu.binds;
    let at = s.menu.cursor[KEYS_PAGE].min(binds.len() - 1);
    let top = s.menu.top[KEYS_PAGE];
    for slot in 0..VISIBLE {
        let Some(bind) = binds.get(top + slot) else {
            rows.push(row(Band::Plain, Vec::new()));
            continue;
        };
        let selected = top + slot == at;
        let value = if selected && s.menu.capture { "< press a key >".to_owned() } else { keys_text(&bind.keys) };
        let mut spans = vec![
            span(LABEL_AT, action_label(bind.action), if selected { Tone::Heading } else { Tone::Text }),
            span(value_at(Page::Controls), value, Tone::Value),
        ];
        if bind.own {
            spans.push(span(WHEN_AT, "yours", Tone::Later));
        }
        rows.push(row(if selected { Band::Selected } else { Band::Plain }, spans));
    }
    rows.push(rule());
    let bind = &binds[at];
    let mut about = vec![format!("Default: {}.", keys_text(&bind.default.to_ascii_uppercase()))];
    about.push("On-screen button prompts show changed keys from the next start.".into());
    for line in about.into_iter().take(ABOUT_ROWS) {
        rows.push(row(Band::Plain, vec![span(1, line, Tone::Text)]));
    }
    for _ in 0..EFFECT_ROWS {
        rows.push(row(Band::Plain, Vec::new()));
    }
    rows.push(row(Band::Plain, vec![span(1, s.menu.note.clone().unwrap_or_default(), Tone::Later)]));
    rows.push(rule());
    let hints = if s.menu.capture {
        "Press the new key or mouse button   Esc/B cancel"
    } else {
        "Up/Down move   Enter rebind   Backspace default   Delete unbind   Esc close"
    };
    rows.push(row(Band::Plain, vec![span(1, hints, Tone::Dim)]));
    overlay::show(Panel { columns: COLUMNS, rows });
}

// ---------------------------------------------------------------------------
// In-Game Mod Menu (`F4`, or `[Mods]` / `[NPCs]` / `[Clothes]` from `F10`)
// ---------------------------------------------------------------------------

const MOD_ITEMS: usize = 6;

fn open_mods_tab(s: &mut State) {
    s.menu.mods_view = true;
    s.menu.npcs_view = false;
    s.menu.clothes_view = false;
    s.menu.edit = None;
    s.menu.capture = false;
    s.menu.note = None;
    if s.menu.npc_roster.is_empty() {
        s.menu.npc_roster = crate::trainer::discover_npc_roster();
    }
    if s.menu.cloth_catalog.is_empty() {
        s.menu.cloth_catalog = crate::trainer::discover_clothing_catalog();
    }
}

fn open_npcs_tab(s: &mut State) {
    s.menu.mods_view = false;
    s.menu.npcs_view = true;
    s.menu.clothes_view = false;
    s.menu.edit = None;
    s.menu.capture = false;
    s.menu.note = None;
    s.menu.npc_roster = crate::trainer::discover_npc_roster();
    let count = filtered_npc_indices(&s.menu).len();
    if count == 0 {
        s.menu.npc_cursor = 0;
        s.menu.npc_top = 0;
    } else if s.menu.npc_cursor >= count {
        s.menu.npc_cursor = count - 1;
        s.menu.npc_top = s.menu.npc_cursor.saturating_sub(VISIBLE - 1);
    }
}

fn open_clothes_tab(s: &mut State) {
    s.menu.mods_view = false;
    s.menu.npcs_view = false;
    s.menu.clothes_view = true;
    s.menu.edit = None;
    s.menu.capture = false;
    s.menu.note = None;
    if s.menu.cloth_catalog.is_empty() {
        s.menu.cloth_catalog = crate::trainer::discover_clothing_catalog();
    }
    clamp_clothes_cursor(&mut s.menu);
}

fn mod_tab_bar(pages: &[Option<Page>], active_mod_tab: usize) -> Vec<(u16, String, bool)> {
    let compact = pages.len() > 3;
    let mut items: Vec<(String, bool)> = (0..pages.len())
        .map(|i| {
            let nm = if compact {
                match PAGES[i] {
                    Some(Page::Picture) => "Pic",
                    Some(Page::Controls) => "Ctrl",
                    Some(Page::DualSense) => "Pad",
                    None => "Keys",
                }
            } else {
                page_name(i)
            };
            (format!(" {nm} "), false)
        })
        .collect();
    for (idx, name) in ["Mods", "NPCs", "Clothes"].iter().enumerate() {
        if idx == active_mod_tab {
            items.push((format!("[{name}]"), true));
        } else {
            items.push((format!(" {name} "), false));
        }
    }
    let width: u16 = items.iter().map(|(t, _)| t.len() as u16 + 1).sum();
    let mut col = COLUMNS.saturating_sub(width).max(13);
    items
        .into_iter()
        .map(|(text, on)| {
            let at = col;
            col += text.len() as u16 + 1;
            (at, text, on)
        })
        .collect()
}

fn fit_chars(text: &str, max: usize) -> String {
    let count = text.chars().count();
    if count <= max {
        return text.to_owned();
    }
    if max <= 1 {
        return String::new();
    }
    let mut out: String = text.chars().take(max - 1).collect();
    out.push('…');
    out
}

fn filtered_npc_indices(menu: &Menu) -> Vec<usize> {
    use crate::trainer::NpcCategory;
    let cat = NpcCategory::ALL[menu.npc_cat % NpcCategory::ALL.len()];
    menu.npc_roster
        .iter()
        .enumerate()
        .filter_map(|(i, e)| {
            let keep = match cat {
                NpcCategory::All => true,
                NpcCategory::Logged => e.logged_nearby || e.category == NpcCategory::Logged,
                other => e.category == other,
            };
            keep.then_some(i)
        })
        .collect()
}

fn act_on_mods(s: &mut State, act: u32) {
    use crate::trainer::{self, ModAction};

    if act & BACK != 0 {
        close(s);
        return;
    }
    if act & PREV_PAGE != 0 {
        s.menu.mods_view = false;
        s.menu.page = s.menu.pages().len() - 1;
        s.menu.note = None;
        return;
    }
    if act & NEXT_PAGE != 0 {
        open_npcs_tab(s);
        return;
    }
    if act & UP != 0 {
        s.menu.mod_cursor = (s.menu.mod_cursor + MOD_ITEMS - 1) % MOD_ITEMS;
        s.menu.note = None;
        return;
    }
    if act & DOWN != 0 {
        s.menu.mod_cursor = (s.menu.mod_cursor + 1) % MOD_ITEMS;
        s.menu.note = None;
        return;
    }
    let delta = if act & LEFT != 0 { -1isize } else if act & RIGHT != 0 { 1 } else { 0 };
    if delta == 0 && act & CONFIRM == 0 {
        return;
    }

    match s.menu.mod_cursor {
        0 => {
            let on = trainer::toggle_god();
            s.menu.note = Some(if on {
                "God Mode enabled — you are invincible.".into()
            } else {
                "God Mode disabled.".into()
            });
        }
        1 => {
            open_npcs_tab(s);
        }
        2 => {
            open_clothes_tab(s);
        }
        3 => {
            trainer::request_action(ModAction::SwitchNearbyNpc);
            s.menu.note = Some("Switching into the closest nearby NPC...".into());
        }
        4 => {
            trainer::request_action(ModAction::RestoreOriginalNpc);
            s.menu.note = Some("Restoring your original character...".into());
        }
        5 => {
            trainer::request_action(ModAction::ScanNpcCatalog);
            s.menu.note = Some("Scanning all nearby NPCs into npc_catalog.csv...".into());
        }
        _ => {}
    }
}

fn show_mods(s: &State) {
    use crate::trainer;

    let mut rows = Vec::new();
    let mut title = vec![span(1, "Mod Menu", Tone::Heading)];
    for (col, text, on) in mod_tab_bar(s.menu.pages(), 0) {
        title.push(span(col, text, if on { Tone::Value } else { Tone::Dim }));
    }
    rows.push(row(Band::Title, title));
    rows.push(row(
        Band::Plain,
        vec![span(1, "God Mode, character/NPC switching, and modular clothes editor.", Tone::Dim)],
    ));
    rows.push(row(
        Band::Plain,
        vec![span(1, "Use Tab/RB to open [NPCs] or [Clothes] directly.", Tone::Dim)],
    ));
    rows.push(rule());

    let god_on = trainer::god();
    let npc_now = trainer::npc_status();
    let npc_total = s.menu.npc_roster.len();
    let npc_logged = trainer::npc_catalog_count();
    let cloth_total = s.menu.cloth_catalog.len();
    let cloth_now = trainer::wardrobe_status();

    let entries: [(&str, String, Tone, &str, Tone, String); MOD_ITEMS] = [
        (
            "God Mode",
            if god_on { "On".into() } else { "Off".into() },
            if god_on { Tone::Now } else { Tone::Value },
            "toggle",
            Tone::Dim,
            "Makes your active character invincible and immune to damage.".into(),
        ),
        (
            "Browse All Characters",
            if npc_total > 0 { format!("Open [NPCs] ({npc_total} models)") } else { "Open [NPCs] tab".into() },
            Tone::Value,
            "tab",
            Tone::Now,
            "Pick any story character, civilian, animal, bird, or fish from the [NPCs] tab.".into(),
        ),
        (
            "Modular Clothes",
            if cloth_total > 0 { format!("Open [Clothes] ({cloth_total} items)") } else { format!("Open [Clothes] ({cloth_now})") },
            Tone::Value,
            "tab",
            Tone::Now,
            "Swap tops, jackets, hoodies, pants, shorts, shoes, hats, shades, and remove slots live.".into(),
        ),
        (
            "Switch to Nearby NPC",
            format!("Next ({})", fit_chars(&npc_now, 22)),
            Tone::Value,
            "switch",
            Tone::Dim,
            "Take direct control of the closest living NPC around you; press repeatedly to cycle.".into(),
        ),
        (
            "Restore Original Char",
            "Press Enter to switch back".into(),
            Tone::Later,
            "restore",
            Tone::Dim,
            "Return control to your original protagonist character.".into(),
        ),
        (
            "NPC Catalog Logger",
            format!("{npc_logged} logged (Enter: scan now)"),
            Tone::Value,
            "auto",
            Tone::Dim,
            "Passively logs nearby NPC model hashes into npc_catalog.csv beside winmac.exe.".into(),
        ),
    ];

    for slot in 0..VISIBLE {
        let Some((label, val, vtone, tag, ttone, _)) = entries.get(slot) else {
            rows.push(row(Band::Plain, Vec::new()));
            continue;
        };
        let selected = slot == s.menu.mod_cursor;
        rows.push(row(
            if selected { Band::Selected } else { Band::Plain },
            vec![
                span(LABEL_AT, *label, if selected { Tone::Heading } else { Tone::Text }),
                span(28, fit_chars(val, 30), *vtone),
                span(WHEN_AT, *tag, *ttone),
            ],
        ));
    }

    rows.push(rule());
    let desc = entries.get(s.menu.mod_cursor).map_or("", |e| e.5.as_str());
    let mut about = wrap(desc, (COLUMNS - 2) as usize);
    about.resize(ABOUT_ROWS, String::new());
    for line in about.into_iter().take(ABOUT_ROWS) {
        rows.push(row(Band::Plain, vec![span(1, line, Tone::Text)]));
    }
    for _ in 0..EFFECT_ROWS {
        rows.push(row(Band::Plain, Vec::new()));
    }
    rows.push(row(
        Band::Plain,
        vec![span(1, fit_chars(&s.menu.note.clone().unwrap_or_default(), (COLUMNS - 2) as usize), Tone::Now)],
    ));
    rows.push(rule());
    rows.push(row(
        Band::Plain,
        vec![span(1, "Up/Down move   Left/Right/Enter change   Tab/LB/RB page   Esc/B/F4 close", Tone::Dim)],
    ));
    overlay::show(Panel { columns: COLUMNS, rows });
}

fn act_on_npcs(s: &mut State, act: u32) {
    use crate::trainer::{self, NpcCategory};

    if act & BACK != 0 {
        close(s);
        return;
    }
    if act & PREV_PAGE != 0 {
        open_mods_tab(s);
        return;
    }
    if act & NEXT_PAGE != 0 {
        open_clothes_tab(s);
        return;
    }
    if act & (LEFT | RIGHT) != 0 {
        let total = NpcCategory::ALL.len() as isize;
        let step: isize = if act & LEFT != 0 { -1 } else { 1 };
        s.menu.npc_cat = ((s.menu.npc_cat as isize + step).rem_euclid(total)) as usize;
        s.menu.npc_cursor = 0;
        s.menu.npc_top = 0;
        s.menu.note = None;
        return;
    }

    let list = filtered_npc_indices(&s.menu);
    if list.is_empty() {
        return;
    }
    let n = list.len();
    let cur = s.menu.npc_cursor.min(n - 1);
    if act & UP != 0 {
        s.menu.npc_cursor = (cur + n - 1) % n;
        s.menu.note = None;
    } else if act & DOWN != 0 {
        s.menu.npc_cursor = (cur + 1) % n;
        s.menu.note = None;
    } else if act & CONFIRM != 0 {
        let entry = &s.menu.npc_roster[list[cur]];
        trainer::request_npc_model(entry.model, entry.display_name.clone());
        s.menu.note = Some(format!("Spawning & switching to {}...", entry.display_name));
    }

    let at = s.menu.npc_cursor;
    if at < s.menu.npc_top {
        s.menu.npc_top = at;
    } else if at >= s.menu.npc_top + VISIBLE {
        s.menu.npc_top = at + 1 - VISIBLE;
    }
}

fn show_npcs(s: &State) {
    use crate::trainer::NpcCategory;

    let mut rows = Vec::new();
    let mut title = vec![span(1, "NPC Browser", Tone::Heading)];
    for (col, text, on) in mod_tab_bar(s.menu.pages(), 1) {
        title.push(span(col, text, if on { Tone::Value } else { Tone::Dim }));
    }
    rows.push(row(Band::Title, title));

    let cat = NpcCategory::ALL[s.menu.npc_cat % NpcCategory::ALL.len()];
    let list = filtered_npc_indices(&s.menu);
    let total = list.len();
    let pos_str = if total == 0 {
        "0/0".into()
    } else {
        format!("{}/{}", s.menu.npc_cursor.min(total - 1) + 1, total)
    };
    rows.push(row(
        Band::Plain,
        vec![
            span(1, format!("Category: < {} ({total}) >", cat.label()), Tone::Now),
            span(COLUMNS.saturating_sub(pos_str.len() as u16 + 1), pos_str, Tone::Dim),
        ],
    ));
    rows.push(row(
        Band::Plain,
        vec![span(1, "Left/Right filter category   Up/Down scroll   Enter turn into NPC", Tone::Dim)],
    ));
    rows.push(rule());

    if list.is_empty() {
        rows.push(row(
            Band::Plain,
            vec![span(2, "No models in this category (place ped_roster.tsv beside winmac.exe).", Tone::Later)],
        ));
        for _ in 1..VISIBLE {
            rows.push(row(Band::Plain, Vec::new()));
        }
    } else {
        let cur = s.menu.npc_cursor.min(total - 1);
        let top = s.menu.npc_top.min(total.saturating_sub(1));
        for slot in 0..VISIBLE {
            let idx = top + slot;
            let Some(&roster_i) = list.get(idx) else {
                rows.push(row(Band::Plain, Vec::new()));
                continue;
            };
            let entry = &s.menu.npc_roster[roster_i];
            let selected = idx == cur;
            let badge = if entry.logged_nearby && cat != NpcCategory::Logged {
                "nearby"
            } else {
                entry.category.badge()
            };
            let short_hex = format!("0x{:08X}..", (entry.model >> 32) as u32);
            rows.push(row(
                if selected { Band::Selected } else { Band::Plain },
                vec![
                    span(2, fit_chars(&entry.display_name, 42), if selected { Tone::Heading } else { Tone::Text }),
                    span(47, short_hex, Tone::Dim),
                    span(64, badge, if selected { Tone::Now } else { Tone::Value }),
                ],
            ));
        }
    }

    rows.push(rule());
    let detail_lines = if let Some(&ri) = list.get(s.menu.npc_cursor) {
        let e = &s.menu.npc_roster[ri];
        (
            format!("Model: {}", fit_chars(&e.raw_name, (COLUMNS - 9) as usize)),
            format!("Hash:  0x{:016X}   Category: {}", e.model, e.category.label()),
        )
    } else {
        (String::new(), String::new())
    };
    rows.push(row(Band::Plain, vec![span(1, detail_lines.0, Tone::Text)]));
    rows.push(row(Band::Plain, vec![span(1, detail_lines.1, Tone::Dim)]));
    for _ in 0..EFFECT_ROWS {
        rows.push(row(Band::Plain, Vec::new()));
    }
    rows.push(row(
        Band::Plain,
        vec![span(1, fit_chars(&s.menu.note.clone().unwrap_or_default(), (COLUMNS - 2) as usize), Tone::Now)],
    ));
    rows.push(rule());
    rows.push(row(
        Band::Plain,
        vec![span(1, "Up/Down scroll   Left/Right category   Enter switch   Tab/LB/RB page   Esc close", Tone::Dim)],
    ));
    overlay::show(Panel { columns: COLUMNS, rows });
}

// ---------------------------------------------------------------------------
// In-Game Modular Clothes / Wardrobe Editor (`[Clothes]` tab)
// ---------------------------------------------------------------------------

struct QuickClothAction {
    label: &'static str,
    badge: &'static str,
    desc: &'static str,
}

const QUICK_CLOTH_ACTIONS: &[QuickClothAction] = &[
    QuickClothAction {
        label: "Body Rig Filter",
        badge: "filter",
        desc: "Switch between Auto (matches your character), Male rig (MR1), Female rig (FR1), or All clothing.",
    },
    QuickClothAction {
        label: "Randomize Full Outfit",
        badge: "mix",
        desc: "Combine a fresh random top, bottoms, shoes, and optional jacket/shades matching your character rig.",
    },
    QuickClothAction {
        label: "Copy Nearest NPC's Outfit",
        badge: "copy",
        desc: "Wear the closest nearby NPC's modular outfit on your character while keeping your own face and head.",
    },
    QuickClothAction {
        label: "Reset to Base Outfit",
        badge: "reset",
        desc: "Restore your character's default base outfit.",
    },
    QuickClothAction {
        label: "Remove Hat / Helmet",
        badge: "clear",
        desc: "Take off any hat, cap, beanie, helmet, or bandana currently equipped.",
    },
    QuickClothAction {
        label: "Remove Glasses / Shades",
        badge: "clear",
        desc: "Take off sunglasses, glasses, or goggles.",
    },
    QuickClothAction {
        label: "Remove Mask",
        badge: "clear",
        desc: "Take off any equipped mask or face bandana.",
    },
    QuickClothAction {
        label: "Remove Jacket / Coat",
        badge: "clear",
        desc: "Take off outerwear jackets, coats, vests, and gilets.",
    },
    QuickClothAction {
        label: "Remove Hoodie / Sweatshirt",
        badge: "clear",
        desc: "Take off hoodies and sweatshirts.",
    },
    QuickClothAction {
        label: "Remove Top / Shirt",
        badge: "clear",
        desc: "Take off shirts, t-shirts, tank tops, hoodies, jackets, and full-body tops.",
    },
    QuickClothAction {
        label: "Remove Pants / Shorts / Skirt",
        badge: "clear",
        desc: "Remove lower-body garments (pants, shorts, skirts, dresses, swimwear).",
    },
    QuickClothAction {
        label: "Remove Shoes / Boots",
        badge: "clear",
        desc: "Take off shoes, sneakers, boots, and socks.",
    },
    QuickClothAction {
        label: "Remove Armor / Backpack",
        badge: "clear",
        desc: "Take off torso armor and backpacks.",
    },
    QuickClothAction {
        label: "Remove Jewelry & Accessories",
        badge: "clear",
        desc: "Take off necklaces, watches, bracelets, gloves, headphones, and neckwear.",
    },
];

fn effective_clothing_rig() -> char {
    use crate::trainer::{ClothingRigFilter, clothing_rig_filter, player_rig};
    match clothing_rig_filter() {
        ClothingRigFilter::Auto => player_rig(),
        ClothingRigFilter::Male => 'M',
        ClothingRigFilter::Female => 'F',
        ClothingRigFilter::All => 'A',
    }
}

fn filtered_clothing_indices(menu: &Menu) -> Vec<usize> {
    use crate::trainer::ClothingCategory;
    let cat = ClothingCategory::ALL[menu.cloth_cat % ClothingCategory::ALL.len()];
    if cat == ClothingCategory::QuickActions {
        return Vec::new();
    }
    let rig = effective_clothing_rig();
    menu.cloth_catalog
        .iter()
        .enumerate()
        .filter_map(|(i, e)| {
            let cat_ok = cat == ClothingCategory::All || e.category == cat;
            let rig_ok = rig == 'A' || e.rig == 'A' || e.rig == rig;
            (cat_ok && rig_ok).then_some(i)
        })
        .collect()
}

fn clamp_clothes_cursor(menu: &mut Menu) {
    use crate::trainer::ClothingCategory;
    let cat = ClothingCategory::ALL[menu.cloth_cat % ClothingCategory::ALL.len()];
    let count = if cat == ClothingCategory::QuickActions {
        QUICK_CLOTH_ACTIONS.len()
    } else {
        filtered_clothing_indices(menu).len()
    };
    if count == 0 {
        menu.cloth_cursor = 0;
        menu.cloth_top = 0;
    } else {
        if menu.cloth_cursor >= count {
            menu.cloth_cursor = count - 1;
        }
        if menu.cloth_cursor < menu.cloth_top {
            menu.cloth_top = menu.cloth_cursor;
        } else if menu.cloth_cursor >= menu.cloth_top + VISIBLE {
            menu.cloth_top = menu.cloth_cursor + 1 - VISIBLE;
        }
    }
}

fn pick_random_outfit_items(menu: &mut Menu) -> Vec<u32> {
    use crate::trainer::ClothingCategory;
    menu.cloth_rng = menu.cloth_rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
    let mut seed = menu.cloth_rng ^ 0x9E37_79B9_7F4A_7C15;
    let mut next_usize = |len: usize| -> usize {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        ((seed >> 16) as usize) % len
    };
    let rig = effective_clothing_rig();
    let rig = if rig == 'A' { 'M' } else { rig };
    let slots: &[&[ClothingCategory]] = &[
        &[ClothingCategory::Tops, ClothingCategory::Shirts, ClothingCategory::Hoodies],
        &[ClothingCategory::Pants, ClothingCategory::Shorts],
        &[ClothingCategory::Shoes],
        &[ClothingCategory::Jackets, ClothingCategory::Eyewear, ClothingCategory::Hats],
    ];
    let mut picks = Vec::new();
    for group in slots {
        let pool: Vec<u32> = menu
            .cloth_catalog
            .iter()
            .filter(|e| group.contains(&e.category) && (e.rig == rig || e.rig == 'A'))
            .map(|e| e.hash)
            .collect();
        if !pool.is_empty() {
            picks.push(pool[next_usize(pool.len())]);
        }
    }
    picks
}

fn act_on_clothes(s: &mut State, act: u32) {
    use crate::trainer::{self, ClothingCategory, ClothingRequest, ClothingRigFilter};

    if act & BACK != 0 {
        close(s);
        return;
    }
    if act & PREV_PAGE != 0 {
        open_npcs_tab(s);
        return;
    }
    if act & NEXT_PAGE != 0 {
        s.menu.clothes_view = false;
        s.menu.npcs_view = false;
        s.menu.mods_view = false;
        s.menu.page = 0;
        s.menu.note = None;
        return;
    }
    if act & (LEFT | RIGHT) != 0 {
        let total = ClothingCategory::ALL.len() as isize;
        let step: isize = if act & LEFT != 0 { -1 } else { 1 };
        s.menu.cloth_cat = ((s.menu.cloth_cat as isize + step).rem_euclid(total)) as usize;
        s.menu.cloth_cursor = 0;
        s.menu.cloth_top = 0;
        s.menu.note = None;
        return;
    }

    let cat = ClothingCategory::ALL[s.menu.cloth_cat % ClothingCategory::ALL.len()];
    if cat == ClothingCategory::QuickActions {
        let n = QUICK_CLOTH_ACTIONS.len();
        let cur = s.menu.cloth_cursor.min(n - 1);
        if act & UP != 0 {
            s.menu.cloth_cursor = (cur + n - 1) % n;
            s.menu.note = None;
        } else if act & DOWN != 0 {
            s.menu.cloth_cursor = (cur + 1) % n;
            s.menu.note = None;
        } else if act & CONFIRM != 0 {
            match cur {
                0 => {
                    let all = ClothingRigFilter::ALL;
                    let idx = all.iter().position(|&f| f == trainer::clothing_rig_filter()).unwrap_or(0);
                    let next = all[(idx + 1) % all.len()];
                    trainer::set_clothing_rig_filter(next);
                    s.menu.note = Some(format!("Body rig filter: {}.", next.label(trainer::player_rig())));
                }
                1 => {
                    let items = pick_random_outfit_items(&mut s.menu);
                    if items.is_empty() {
                        s.menu.note = Some("No clothing_items.tsv catalog loaded beside winmac.exe.".into());
                    } else {
                        trainer::request_clothing(ClothingRequest::RandomOutfit { items });
                        s.menu.note = Some("Building & applying a random modular outfit...".into());
                    }
                }
                2 => {
                    trainer::request_clothing(ClothingRequest::CopyNearbyNpcOutfit);
                    s.menu.note = Some("Copying the closest nearby NPC's outfit...".into());
                }
                3 => {
                    trainer::request_clothing(ClothingRequest::ResetBaseOutfit);
                    s.menu.note = Some("Restoring character's base outfit...".into());
                }
                4 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0x9925_C067, 0x119F_1244, 0xB8F8_D0AE],
                        label: "Hat / Helmet".into(),
                    });
                    s.menu.note = Some("Removing hat / helmet...".into());
                }
                5 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0xD49A_5421, 0xAA76_2282, 0x7A4C_DFC3],
                        label: "Glasses / Shades".into(),
                    });
                    s.menu.note = Some("Removing glasses / shades...".into());
                }
                6 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0x7505_EF42, 0xB8F8_D0AE],
                        label: "Mask".into(),
                    });
                    s.menu.note = Some("Removing mask...".into());
                }
                7 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0xB82D_0DBA, 0xAC64_1C9A, 0x485E_E834],
                        label: "Jacket / Coat".into(),
                    });
                    s.menu.note = Some("Removing jacket / coat...".into());
                }
                8 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0x70D4_BE6A, 0x690F_FEE0],
                        label: "Hoodie / Sweatshirt".into(),
                    });
                    s.menu.note = Some("Removing hoodie / sweatshirt...".into());
                }
                9 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0xB717_4333, 0x1B3E_549C, 0x3F50_F104],
                        label: "Top / Shirt".into(),
                    });
                    s.menu.note = Some("Removing top / shirt...".into());
                }
                10 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0x1D4C_528A, 0x9173_11A8, 0xA0E3_AB7F, 0xE067_789F, 0xAC82_AD6B, 0x1FA3_2872],
                        label: "Bottoms".into(),
                    });
                    s.menu.note = Some("Removing bottoms...".into());
                }
                11 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0xD7C6_BADD, 0x777E_C6EF, 0x7B42_0F92],
                        label: "Shoes / Boots".into(),
                    });
                    s.menu.note = Some("Removing shoes / boots...".into());
                }
                12 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0xF8BB_65BE, 0xA0D2_7180],
                        label: "Armor / Backpack".into(),
                    });
                    s.menu.note = Some("Removing armor / backpack...".into());
                }
                13 => {
                    trainer::request_clothing(ClothingRequest::RemoveSlot {
                        tags: vec![0x284F_1925, 0x7FE8_4E9E, 0xE42F_A6F7, 0xEABE_0032, 0xBCC9_A791, 0x5FC2_9285],
                        label: "Accessories".into(),
                    });
                    s.menu.note = Some("Removing jewelry & accessories...".into());
                }
                _ => {}
            }
        }
        clamp_clothes_cursor(&mut s.menu);
        return;
    }

    let list = filtered_clothing_indices(&s.menu);
    if list.is_empty() {
        return;
    }
    let n = list.len();
    let cur = s.menu.cloth_cursor.min(n - 1);
    if act & UP != 0 {
        s.menu.cloth_cursor = (cur + n - 1) % n;
        s.menu.note = None;
    } else if act & DOWN != 0 {
        s.menu.cloth_cursor = (cur + 1) % n;
        s.menu.note = None;
    } else if act & CONFIRM != 0 {
        let e = &s.menu.cloth_catalog[list[cur]];
        trainer::request_clothing(ClothingRequest::EquipItem {
            hash: e.hash,
            tag: e.tag,
            category: e.category,
            name: e.display_name.clone(),
        });
        s.menu.note = Some(format!("Equipping {}...", e.display_name));
    }
    clamp_clothes_cursor(&mut s.menu);
}

fn show_clothes(s: &State) {
    use crate::trainer::{self, ClothingCategory};

    let mut rows = Vec::new();
    let mut title = vec![span(1, "Wardrobe", Tone::Heading)];
    for (col, text, on) in mod_tab_bar(s.menu.pages(), 2) {
        title.push(span(col, text, if on { Tone::Value } else { Tone::Dim }));
    }
    rows.push(row(Band::Title, title));

    let cat = ClothingCategory::ALL[s.menu.cloth_cat % ClothingCategory::ALL.len()];
    let rig_label = trainer::clothing_rig_filter().label(trainer::player_rig());
    let list = filtered_clothing_indices(&s.menu);
    let total = if cat == ClothingCategory::QuickActions {
        QUICK_CLOTH_ACTIONS.len()
    } else {
        list.len()
    };
    let pos_str = if total == 0 {
        "0/0".into()
    } else {
        format!("{}/{}", s.menu.cloth_cursor.min(total - 1) + 1, total)
    };
    rows.push(row(
        Band::Plain,
        vec![
            span(1, format!("Slot: < {} ({total}) >", cat.label()), Tone::Now),
            span(COLUMNS.saturating_sub(pos_str.len() as u16 + 1), pos_str, Tone::Dim),
        ],
    ));
    rows.push(row(
        Band::Plain,
        vec![span(
            1,
            fit_chars(
                &format!("Rig: {rig_label}   Left/Right slot   Up/Down scroll   Enter equip"),
                (COLUMNS - 2) as usize,
            ),
            Tone::Dim,
        )],
    ));
    rows.push(rule());

    if cat == ClothingCategory::QuickActions {
        let cur = s.menu.cloth_cursor.min(QUICK_CLOTH_ACTIONS.len() - 1);
        let top = s.menu.cloth_top.min(QUICK_CLOTH_ACTIONS.len().saturating_sub(1));
        for slot in 0..VISIBLE {
            let idx = top + slot;
            let Some(item) = QUICK_CLOTH_ACTIONS.get(idx) else {
                rows.push(row(Band::Plain, Vec::new()));
                continue;
            };
            let selected = idx == cur;
            let val = if idx == 0 {
                format!("< {rig_label} >")
            } else {
                "Press Enter".into()
            };
            rows.push(row(
                if selected { Band::Selected } else { Band::Plain },
                vec![
                    span(2, fit_chars(item.label, 34), if selected { Tone::Heading } else { Tone::Text }),
                    span(38, fit_chars(&val, 24), if idx == 0 { Tone::Now } else { Tone::Value }),
                    span(65, item.badge, if selected { Tone::Now } else { Tone::Dim }),
                ],
            ));
        }
    } else if list.is_empty() {
        rows.push(row(
            Band::Plain,
            vec![span(2, "No items for this slot/rig (place clothing_items.tsv beside winmac.exe).", Tone::Later)],
        ));
        for _ in 1..VISIBLE {
            rows.push(row(Band::Plain, Vec::new()));
        }
    } else {
        let cur = s.menu.cloth_cursor.min(total - 1);
        let top = s.menu.cloth_top.min(total.saturating_sub(1));
        for slot in 0..VISIBLE {
            let idx = top + slot;
            let Some(&ci) = list.get(idx) else {
                rows.push(row(Band::Plain, Vec::new()));
                continue;
            };
            let entry = &s.menu.cloth_catalog[ci];
            let selected = idx == cur;
            let rig_tag = match entry.rig {
                'M' => "MR1",
                'F' => "FR1",
                _ => "ALL",
            };
            rows.push(row(
                if selected { Band::Selected } else { Band::Plain },
                vec![
                    span(2, fit_chars(&entry.display_name, 54), if selected { Tone::Heading } else { Tone::Text }),
                    span(58, rig_tag, Tone::Dim),
                    span(64, entry.category.badge(), if selected { Tone::Now } else { Tone::Value }),
                ],
            ));
        }
    }

    rows.push(rule());
    let detail_lines = if cat == ClothingCategory::QuickActions {
        let desc = QUICK_CLOTH_ACTIONS
            .get(s.menu.cloth_cursor)
            .map_or("", |a| a.desc);
        let mut w = wrap(desc, (COLUMNS - 2) as usize);
        w.resize(2, String::new());
        (w[0].clone(), w[1].clone())
    } else if let Some(&ci) = list.get(s.menu.cloth_cursor) {
        let e = &s.menu.cloth_catalog[ci];
        (
            format!("Item: {}", fit_chars(&e.display_name, (COLUMNS - 8) as usize)),
            format!(
                "Hash: 0x{:08X}   Rig: {}   Last: {}",
                e.hash,
                if e.rig == 'M' { "Male" } else if e.rig == 'F' { "Female" } else { "All" },
                fit_chars(&trainer::wardrobe_status(), 30)
            ),
        )
    } else {
        (String::new(), format!("Status: {}", trainer::wardrobe_status()))
    };
    rows.push(row(Band::Plain, vec![span(1, detail_lines.0, Tone::Text)]));
    rows.push(row(Band::Plain, vec![span(1, detail_lines.1, Tone::Dim)]));
    for _ in 0..EFFECT_ROWS {
        rows.push(row(Band::Plain, Vec::new()));
    }
    rows.push(row(
        Band::Plain,
        vec![span(1, fit_chars(&s.menu.note.clone().unwrap_or_default(), (COLUMNS - 2) as usize), Tone::Now)],
    ));
    rows.push(rule());
    rows.push(row(
        Band::Plain,
        vec![span(1, "Up/Down scroll   Left/Right slot   Enter equip/action   Tab/LB/RB page   Esc close", Tone::Dim)],
    ));
    overlay::show(Panel { columns: COLUMNS, rows });
}

#[cfg(test)]
mod page_tests {
    use super::*;
    use crate::settings::{Opt, options::SETTINGS, parse};

    #[test]
    fn silent_usb_hint_fits_and_clears_on_recovery() {
        use winmac_gpu::dualsense::UsbStatus::*;
        let normal = dualsense_heading(Off, false);
        for allowed in [false, true] {
            let (hint, tone) = dualsense_heading(SilentOutput, allowed);
            assert_eq!(tone, Tone::Later);
            assert!(hint.is_ascii() && 1 + hint.len() < (WHEN_AT + 6) as usize);
            assert!(hint.starts_with("USB silent"));
            assert_eq!(hint.contains("Temporary USB volume"), !allowed);
            for status in [Off, Trace, Muted, Multiple, Unavailable, Open, Sending] {
                assert_eq!(dualsense_heading(status, allowed), normal);
            }
        }
    }

    #[test]
    fn inactive_driving_keeps_saved_resistance_and_rejects_edits() {
        let def = SETTINGS.iter().find(|o| o.key == "dualsense_resistance").unwrap();
        let saved = parse(def, "25%").unwrap();
        let mut s = State {
            path: Default::default(),
            file: file::File::parse("[dualsense]\ndualsense_resistance = 25%\n"),
            opts: vec![Opt { def, wanted: saved }],
            menu: Menu::default(),
            drawn: true,
        };
        s.menu.route(true);
        act_on(&mut s, PREV_PAGE);
        assert!(inactive(def.target));
        assert!(!inactive(Target::DualSense(winmac_gpu::dualsense::Control::Grip)));
        act_on(&mut s, CONFIRM);
        assert!(s.menu.edit.is_none());
        assert_eq!(s.opts[0].wanted, saved);
        let help = super::super::ours_status(def.target);
        assert!(help.contains("Adaptive triggers for driving"));
        assert!(wrap(&help, (COLUMNS - 2) as usize).len() <= EFFECT_ROWS);
    }

    #[test]
    fn speaker_and_scanner_preferences_are_independent() {
        let mut file = file::File::parse("[dualsense]\ndualsense_scanner = on\ndualsense_speaker_level = 5\n");
        let pick = |file: &file::File, key: &str| {
            let value = file.entries().find(|e| e.key == key).unwrap().value;
            let def = SETTINGS.iter().find(|s| s.key == key).unwrap();
            parse(def, value).unwrap()
        };
        file.set("dualsense_controller_speaker", "off", Page::DualSense);
        assert_eq!(pick(&file, "dualsense_scanner"), Some(1));
        assert_eq!(pick(&file, "dualsense_controller_speaker"), Some(0));
        file.set("dualsense_scanner", "0", Page::DualSense);
        file.set("dualsense_controller_speaker", "on", Page::DualSense);
        let saved = file::File::parse(&file.text());
        assert_eq!(pick(&saved, "dualsense_controller_speaker"), Some(1));
        assert_eq!(pick(&saved, "dualsense_scanner"), Some(0));
        assert_eq!(pick(&saved, "dualsense_speaker_level"), Some(5));
    }

    #[test]
    fn dualsense_tab_disconnect_cancels_edits_and_keeps_other_settings() {
        let path = std::env::temp_dir().join(format!("winmac-pad-{}.ini", std::process::id()));
        let original = "[picture]\nupscaler = spatial\n; keep this\n[controls]\nmouse_speed = 1x\n";
        let mut s = State {
            path: path.clone(),
            file: file::File::parse(original),
            opts: SETTINGS.iter().map(|def| Opt { def, wanted: None }).collect(),
            menu: Menu::default(),
            drawn: true,
        };
        s.opts.push(Opt { def: &super::super::options::TEST_SPEAKER, wanted: None });
        let scanner = s.opts.iter().find(|o| o.def.key == "dualsense_scanner").unwrap().def;
        assert_eq!(parse(scanner, "on"), parse(scanner, "Dispatch"));
        assert_eq!(parse(scanner, "Environmental radio"), Some(Some(2)));
        assert_eq!(parse(scanner, "Automatic"), Some(Some(3)));
        assert_eq!(s.menu.pages(), &[Some(Page::Picture), Some(Page::Controls), None]);
        act_on(&mut s, PREV_PAGE);
        assert_eq!(s.menu.page, KEYS_PAGE);
        show(&s);
        act_on(&mut s, DOWN);
        assert!(s.menu.top[KEYS_PAGE] > 0);
        act_on(&mut s, NEXT_PAGE);
        assert_eq!(s.menu.page, 0);
        s.menu.route(true);
        act_on(&mut s, PREV_PAGE);
        assert_eq!(s.menu.pages()[s.menu.page], Some(Page::DualSense));
        let list = on_page(&s, s.menu.page);
        assert_eq!(list.len(), 11);
        #[cfg(windows)]
        let list = {
            use winmac_gpu::dualsense::{Control, Observer, ask, limiter_enabled};
            ask(Control::Limiter, Some(1));
            assert!(!limiter_enabled()); // a saved preference cannot install the hook
            Observer::Limiter.installed();
            assert!(limiter_enabled());
            ask(Control::Limiter, Some(0));
            assert!(!limiter_enabled());
            ask(Control::Limiter, None);
            let with_limiter = on_page(&s, s.menu.page);
            assert_eq!(with_limiter.len(), 12);
            assert!(with_limiter.iter().any(|&i| s.opts[i].def.key == "dualsense_speed_limiter"));
            Observer::Speaker.installed();
            let all = on_page(&s, s.menu.page);
            assert_eq!(all.len(), 16);
            assert!(all.iter().any(|&i| s.opts[i].def.key == "dualsense_controller_speaker"));
            ask(Control::Speaker, Some(1));
            ask(Control::Scanner, Some(0));
            act_on(&mut s, UP);
            assert_eq!(s.menu.top[s.menu.page], all.len() - VISIBLE);
            act_on(&mut s, CONFIRM);
            assert!(s.menu.edit.is_none());
            assert_eq!(s.file.text(), original);
            ask(Control::Speaker, None);
            ask(Control::Scanner, None);
            act_on(&mut s, DOWN);
            assert!(all.iter().any(|&i| s.opts[i].def.key == "dualsense_scanner"));
            all
        };
        for &i in &list {
            let opt = &s.opts[i];
            assert!(wrap(opt.def.about, (COLUMNS - 2) as usize).len() <= ABOUT_ROWS);
            for (index, c) in opt.def.choices.iter().enumerate() {
                assert_eq!(parse(opt.def, c.text), Some(Some(index)));
            }
            assert_eq!(parse(opt.def, "default"), Some(None));
            assert_eq!(parse(opt.def, "999"), None);
        }
        act_on(&mut s, DOWN); // soft vibration boost
        for action in [CONFIRM, RIGHT, RIGHT, CONFIRM] {
            act_on(&mut s, action);
        }
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.starts_with(original));
        assert!(saved.contains("[dualsense]\ndualsense_boost = light"));
        let file = file::File::parse(&saved);
        let value = file.entries().find(|e| e.key == "dualsense_boost").unwrap().value;
        assert_eq!(parse(s.opts[list[1]].def, value), Some(Some(1)));
        for cycle in 0..128 {
            if cycle != 0 {
                s.menu.route(true);
                act_on(&mut s, PREV_PAGE);
            }
            act_on(&mut s, CONFIRM);
            act_on(&mut s, RIGHT);
            assert!(s.menu.edit.is_some());
            s.menu.route(false);
            assert_eq!(s.menu.page, 0);
            assert!(s.menu.edit.is_none());
        }
        assert_eq!(std::fs::read_to_string(&path).unwrap(), saved);
        s.menu.route(true);
        for action in [PREV_PAGE, CONFIRM, LEFT, LEFT, CONFIRM] {
            act_on(&mut s, action);
        }
        let reset = std::fs::read_to_string(&path).unwrap();
        assert!(reset.contains("dualsense_boost = default"));
        assert_eq!(reset.matches("[dualsense]").count(), 1);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn f10_returns_gameplay_on_the_poll_after_close() {
        let mut s = State {
            path: std::path::PathBuf::new(),
            file: file::File::parse(""),
            opts: SETTINGS.iter().map(|def| Opt { def, wanted: None }).collect(),
            menu: Menu::default(),
            drawn: true,
        };
        for native in [false, true] {
            for close in [BACK, TOGGLE] {
                assert!(poll(&mut s, TOGGLE, native));
                assert!(poll(&mut s, 0, native));
                assert!(poll(&mut s, close, native));
                for _ in 0..500 {
                    assert!(!poll(&mut s, close, native));
                }
                assert!(!poll(&mut s, 0, native));
            }
        }
    }

    #[test]
    fn labels_and_edit_values_fit_on_every_page() {
        for def in SETTINGS.iter().chain([&super::super::options::TEST_SPEAKER]) {
            let at = value_at(def.page);
            assert!(def.label.len() < (at - LABEL_AT) as usize, "{}", def.label);
            let opt = Opt { def, wanted: None };
            for pick in std::iter::once(None).chain((0..def.choices.len()).map(Some)) {
                let value = opt.text(pick);
                assert!(value.len() + 4 < (WHEN_AT - at) as usize, "{}: {value}", def.label);
            }
        }
    }

    #[test]
    fn every_page_has_its_tab_and_its_slots() {
        let menu = Menu::default();
        assert_eq!(menu.cursor.len(), ALL_PAGES);
        assert_eq!(menu.top.len(), ALL_PAGES);
        for page in 0..ALL_PAGES {
            let tabs = tabs(&PAGES, page);
            assert_eq!(tabs.len(), ALL_PAGES);
            // The bracketed tab is the page shown, by its own name.
            let (_, text, on) = &tabs[page];
            assert!(*on && text.contains(page_name(page)), "page {page}: {text}");
            assert_eq!(tabs.iter().filter(|t| t.2).count(), 1);
            // The row fits the panel, after "Settings".
            let (at, text, _) = tabs.last().unwrap();
            assert!(at + text.len() as u16 <= COLUMNS && tabs[0].0 > 10);
        }
    }

    #[test]
    fn the_keys_page_fits_the_panel() {
        assert!(DONT_TOUCH.len() + 1 <= COLUMNS as usize);
        for (key, what) in KEY_LINES.iter().chain(XBOX_KEYS) {
            assert!(LABEL_AT as usize + key.len() < KEY_WHAT_AT as usize, "{key}");
            assert!(KEY_WHAT_AT as usize + what.len() <= COLUMNS as usize, "{what}");
        }
    }
}
