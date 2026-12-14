//! `controls.ini`: the keyboard and mouse bindings and options. The actions, their names and their defaults are
//! LARP's "Classic PC" profile (github.com/larpcity/larp, GPL-3.0-or-later, `docs/controls.example.ini`), for
//! the title's Default controller scheme: A jumps, L3 sprints, B crouches, X is melee, Y enters and interacts.
//!
//! The file is `WINMAC_CONTROLS_FILE`, else `%LOCALAPPDATA%\winmac\data\controls.ini`; it is written with every
//! line commented out on the first run. A line in it replaces that action's keys; `none` unbinds.

use std::collections::HashMap;

/// (action, default keys). Mouse1 left, Mouse2 right, Mouse3 wheel click, Mouse4 back, Mouse5 forward.
pub(super) const ACTIONS: &[(&str, &str)] = &[
    ("move_up", "W"),
    ("move_down", "S"),
    ("move_left", "A"),
    ("move_right", "D"),
    ("walk", "G"),
    ("right_stick_up", "I"),
    ("right_stick_down", "K"),
    ("right_stick_left", "J"),
    ("right_stick_right", "L"),
    ("shoot_key", "MOUSE1"),
    ("aim_key", "MOUSE2, Z"),
    ("sprint", "SPACE"),
    ("confirm", "ENTER"),
    ("jump", "B"),
    ("crouch", "SHIFT"),
    ("reload", "C, CTRL"),
    ("cancel", "BACKSPACE"),
    ("enter_vehicle", "F, E"),
    ("interact", "none"),
    ("melee", "none"),
    ("weapon_wheel", "TAB"),
    ("cover", "Q, MOUSE3"),
    ("look_behind", "N"),
    ("focus", "X, CAPSLOCK"),
    ("view", "M"),
    // Held, both sticks turn round by themselves: the hotwire and other prompts that ask for both sticks turned.
    ("spin", "V"),
    ("menu", "ESC"),
    ("pause", "P"),
    ("map", "none"),
    // The letter comes first: the prompts show it, and at the wheel the arrows drive.
    ("dpad_up", "T, UP"),
    ("dpad_down", "U, DOWN"),
    ("dpad_left", "O, LEFT"),
    ("dpad_right", "Y, RIGHT"),
    ("right_stick_mouse", "ALT"),
    ("drive_gas", "UP"),
    ("drive_brake", "DOWN"),
    ("drive_left", "LEFT"),
    ("drive_right", "RIGHT"),
    ("handbrake", "SPACE"),
    ("horn", "G"),
    ("radio_wheel", "Z, Q"),
    ("headlights", "H"),
    ("soft_trigger", "none"),
    ("left_stick_drag", "MOUSE4"),
    ("right_stick_drag", "R, MOUSE5"),
    ("flight_throttle_up", "W, NUMADD"),
    ("flight_throttle_down", "S, NUMSUBTRACT"),
    ("flight_yaw_left", "A, NUM7"),
    ("flight_yaw_right", "D, NUM9"),
    ("flight_pitch_down", "NUM8, I"),
    ("flight_pitch_up", "NUM5, K"),
    ("flight_roll_left", "NUM4, J"),
    ("flight_roll_right", "NUM6, L"),
    ("flight_fire", "SPACE, NUM0"),
    ("flight_gear", "G"),
];

/// (option, default).
pub(super) const OPTIONS: &[(&str, f32)] = &[
    ("sensitivity", 1.0),
    ("ads_sensitivity", 1.0),
    ("map_drag_speed", 1.0),
    ("invert_y", 0.0),
    ("wheel_invert", 0.0),
    ("keyboard_driving", 1.0),
    ("vehicle_auto_center", 1.0),
    ("walk_scale", 0.4),
    ("soft_trigger_scale", 0.45),
    ("lmb_melee", 1.0),
    ("wheel_radial_panels", 0.0),
    ("stick_drag_range", 400.0),
    ("flight_mouse", 1.0),
    ("scroll_zoom", 1.0),
    // `spin`: 0 turns the sticks up, left, down (anticlockwise), 1 the other way.
    ("spin_flip", 0.0),
];

/// The virtual key of a binding's name; the mouse's buttons are the Windows codes 1, 2, 4, 5, 6.
pub(super) fn key_code(name: &str) -> Option<u8> {
    let name = name.trim().to_ascii_uppercase();
    if let [c] = name.as_bytes()
        && (c.is_ascii_alphanumeric())
    {
        return Some(*c);
    }
    if let Some(n) = name
        .strip_prefix("NUM")
        .and_then(|n| n.parse::<u8>().ok())
        .filter(|n| *n <= 9)
    {
        return Some(0x60 + n);
    }
    if let Some(n) = name
        .strip_prefix('F')
        .and_then(|n| n.parse::<u8>().ok())
        .filter(|n| (1..=12).contains(n))
    {
        return Some(0x6F + n);
    }
    Some(match name.as_str() {
        "MOUSE1" => 0x01,
        "MOUSE2" => 0x02,
        "MOUSE3" => 0x04,
        "MOUSE4" => 0x05,
        "MOUSE5" => 0x06,
        "BACKSPACE" => 0x08,
        "TAB" => 0x09,
        "ENTER" => 0x0D,
        "SHIFT" => 0x10,
        "CTRL" => 0x11,
        "ALT" => 0x12,
        "CAPSLOCK" => 0x14,
        "ESC" => 0x1B,
        "SPACE" => 0x20,
        "PAGEUP" => 0x21,
        "PAGEDOWN" => 0x22,
        "END" => 0x23,
        "HOME" => 0x24,
        "LEFT" => 0x25,
        "UP" => 0x26,
        "RIGHT" => 0x27,
        "DOWN" => 0x28,
        "INSERT" => 0x2D,
        "DELETE" => 0x2E,
        "LSHIFT" => 0xA0,
        "RSHIFT" => 0xA1,
        "LCTRL" => 0xA2,
        "RCTRL" => 0xA3,
        "LALT" => 0xA4,
        "RALT" => 0xA5,
        "NUMMULTIPLY" => 0x6A,
        "NUMADD" => 0x6B,
        "NUMSUBTRACT" => 0x6D,
        "NUMDECIMAL" => 0x6E,
        "NUMDIVIDE" => 0x6F,
        _ => return None,
    })
}

/// Shift, Ctrl and Alt stand for either side's key.
fn codes(list: &str) -> Vec<u8> {
    list.split(',')
        .filter_map(key_code)
        .flat_map(|vk| match vk {
            0x10 => vec![0xA0, 0xA1],
            0x11 => vec![0xA2, 0xA3],
            0x12 => vec![0xA4, 0xA5],
            vk => vec![vk],
        })
        .collect()
}

#[derive(Clone, Debug)]
pub(super) struct Bindings {
    keys: HashMap<&'static str, Vec<u8>>,
    options: HashMap<&'static str, f32>,
}

impl Default for Bindings {
    fn default() -> Self {
        Self::parse("")
    }
}

impl Bindings {
    /// The defaults with `text`'s lines over them.
    pub(super) fn parse(text: &str) -> Self {
        let mut keys: HashMap<&'static str, Vec<u8>> =
            ACTIONS.iter().map(|&(a, k)| (a, codes(k))).collect();
        let mut options: HashMap<&'static str, f32> = OPTIONS.iter().copied().collect();
        for line in text.trim_start_matches('\u{feff}').lines() {
            let line = line.split(';').next().unwrap_or_default().trim();
            let Some((name, value)) = line.split_once('=') else {
                continue;
            };
            let (name, value) = (name.trim().to_ascii_lowercase(), value.trim());
            if let Some(&(action, _)) = ACTIONS.iter().find(|a| a.0 == name) {
                let found = codes(value);
                if !found.is_empty() || value.eq_ignore_ascii_case("none") {
                    keys.insert(action, found);
                }
            } else if let Some(&(option, _)) = OPTIONS.iter().find(|o| o.0 == name)
                && let Ok(v) = value.parse::<f32>()
                && v.is_finite()
            {
                options.insert(option, v);
            }
        }
        Self { keys, options }
    }

    pub(super) fn keys(&self, action: &str) -> &[u8] {
        self.keys.get(action).map_or(&[], Vec::as_slice)
    }

    pub(super) fn held(&self, action: &str, down: &[u8]) -> bool {
        self.keys(action).iter().any(|vk| down.contains(vk))
    }

    pub(super) fn option(&self, name: &str) -> f32 {
        self.options.get(name).copied().unwrap_or(0.0)
    }

    pub(super) fn set_option(&mut self, name: &str, value: f32) {
        if let Some(&(option, _)) = OPTIONS.iter().find(|o| o.0 == name) {
            self.options.insert(option, value);
        }
    }

    /// The file's first text: every action and option, commented out.
    pub(super) fn template() -> String {
        let mut text = String::from(
            "; WinMac controls. Remove the ';' in front of a line to change it, then restart the game.\n\
             ; Keys: letters, digits, NUM0-NUM9, NUMADD, NUMSUBTRACT, F1-F12, SPACE, SHIFT, CTRL, ALT, TAB, ENTER,\n\
             ; ESC, BACKSPACE, CAPSLOCK, UP, DOWN, LEFT, RIGHT, MOUSE1-MOUSE5. Several: F, E. Unbind: none.\n\
             ; The action names are the pad button they press (sprint = A, crouch = L3, reload = B, jump = X).\n\n",
        );
        for (name, value) in OPTIONS {
            text.push_str(&format!("; {name} = {value}\n"));
        }
        text.push('\n');
        for (name, value) in ACTIONS {
            text.push_str(&format!("; {name} = {value}\n"));
        }
        text
    }
}

/// Reads the file, writing the template when there is none.
pub(super) fn load() -> Bindings {
    let path = std::env::var_os("WINMAC_CONTROLS_FILE")
        .map(std::path::PathBuf::from)
        .or_else(|| {
            std::env::var_os("LOCALAPPDATA").map(|d| {
                std::path::PathBuf::from(d)
                    .join("winmac")
                    .join("data")
                    .join("controls.ini")
            })
        });
    let Some(path) = path else {
        return Bindings::default();
    };
    match std::fs::read_to_string(&path) {
        Ok(text) => {
            tracing::info!(path = %path.display(), "controls: read");
            Bindings::parse(&text)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if let Err(e) = std::fs::write(&path, Bindings::template()) {
                tracing::warn!(path = %path.display(), error = %e, "controls: the template was not written");
            }
            Bindings::default()
        }
        Err(e) => {
            tracing::warn!(path = %path.display(), error = %e, "controls: not read");
            Bindings::default()
        }
    }
}
