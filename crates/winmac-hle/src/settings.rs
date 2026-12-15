//! The layer's settings: the settings file beside the saves and the menu
//! over the game that changes it (F10, [`input`]). Every option is the
//! layer's own ([`options`]): the native Metal backend's picture options
//! and the mouse. None is a setting of the title's, which keeps its own.
//! A change takes effect at once and is written to the file at once.

mod file;
mod menu;
pub mod options;

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};

use options::{SETTINGS, Setting, Target};

pub use menu::{BACK, CONFIRM, DOWN, LEFT, NEXT_PAGE, PREV_PAGE, RIGHT, TOGGLE, UP, input};

/// An option's value: one of its choices, or `None`, its default (what its
/// environment variable says).
type Pick = Option<usize>;

fn launch_pick(target: Target, saved: Pick, explicit: impl Fn(&str) -> bool) -> Pick {
    match target {
        Target::FrameGeneration if explicit("WINMAC_METALFX_FG_EXPLICIT") => None,
        Target::FrameGenerationClean if explicit("WINMAC_METALFX_FG_CLEAN_EXPLICIT") => None,
        _ => saved,
    }
}

#[test]
fn explicit_frame_options_override_only_their_own_saved_choice() {
    use Target::{FrameCounter, FrameGeneration, FrameGenerationClean};
    let fg = |key: &str| key == "WINMAC_METALFX_FG_EXPLICIT";
    let clean = |key: &str| key == "WINMAC_METALFX_FG_CLEAN_EXPLICIT";
    for saved in [None, Some(0), Some(1)] {
        assert_eq!(launch_pick(FrameGeneration, saved, fg), None);
        assert_eq!(launch_pick(FrameGeneration, saved, clean), saved);
        assert_eq!(launch_pick(FrameGenerationClean, saved, clean), None);
        assert_eq!(launch_pick(FrameGenerationClean, saved, fg), saved);
        assert_eq!(launch_pick(FrameCounter, saved, |_| true), saved);
        assert_eq!(launch_pick(FrameGeneration, saved, |_| false), saved);
    }
}

struct Opt {
    def: &'static Setting,
    /// The choice for this run. None uses the launcher's value.
    wanted: Pick,
}

impl Opt {
    /// The number this run gives the layer, if any.
    fn written(&self) -> Option<f64> {
        self.wanted.map(|i| self.def.choices[i].value)
    }

    fn text(&self, pick: Pick) -> String {
        match pick {
            Some(i) => self.def.choices[i].text.to_owned(),
            None => match launcher_value(self.def) {
                Some(value) => format!("default ({value})"),
                None => "default (launcher's)".to_owned(),
            },
        }
    }
}

/// What an option left at default is: the launcher's environment variable for it, or `controls.ini`'s value, as one
/// of the option's choices where one matches. `None` when neither says.
fn launcher_value(def: &options::Setting) -> Option<String> {
    use options::Control as C;
    let env = |name: &str| std::env::var(name).ok().map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
    let raw = match def.target {
        Target::Upscaler => env("WINMAC_FIDELITYFX_METALFX")?,
        Target::FrameGeneration => env("WINMAC_METALFX_FG")?,
        Target::FrameGenerationClean => env("WINMAC_METALFX_FG_CLEAN")?,
        Target::PresentFilter => env("WINMAC_METAL_PRESENT_FILTER")?,
        Target::FrameCounter => env("WINMAC_METAL_FPS_OVERLAY")?,
        Target::Control(C::MouseSpeed) => env("WINMAC_MOUSE_SENS").unwrap_or_else(|| "1".to_owned()),
        Target::Control(control) => {
            let name = match control {
                C::AimSpeed => "ads_sensitivity",
                C::InvertY => "invert_y",
                C::ScrollZoom => "scroll_zoom",
                C::WheelInvert => "wheel_invert",
                C::KeyboardDriving => "keyboard_driving",
                C::AutoCenter => "vehicle_auto_center",
                C::FlightMouse => "flight_mouse",
                C::ClickFights => "lmb_melee",
                C::MouseSpeed => return None,
            };
            crate::modules::gameinput::controls_option(name)?.to_string()
        }
    };
    let number = raw.parse::<f64>().ok();
    let choice = def.choices.iter().find(|c| {
        c.text.eq_ignore_ascii_case(&raw) || number.is_some_and(|n| (n - c.value).abs() < 1e-4)
    });
    Some(choice.map_or(raw, |c| c.text.to_owned()))
}

struct State {
    path: PathBuf,
    file: file::File,
    opts: Vec<Opt>,
    menu: menu::Menu,
    /// Whether a panel shown is drawn in this run ([`load`]).
    drawn: bool,
}

static STATE: Mutex<Option<State>> = Mutex::new(None);

fn state() -> std::sync::MutexGuard<'static, Option<State>> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// The choice of `s` whose text is `value` (any case) or whose number it
/// is; `Some(None)` for `default`, `None` if it is neither.
fn parse(s: &Setting, value: &str) -> Option<Pick> {
    if value.eq_ignore_ascii_case("default") {
        return Some(None);
    }
    if let Some(i) = s.choices.iter().position(|c| c.text.eq_ignore_ascii_case(value)) {
        return Some(Some(i));
    }
    let n = value.parse::<f64>().ok()?;
    s.choices.iter().position(|c| (c.value - n).abs() < 1e-4).map(Some)
}

/// The scaler the settings ask of the FidelityFX stand-in (0 MetalFX
/// temporal, 1 MetalFX spatial, 2 bilinear), or [`AS_ENVIRONMENT`]: read
/// at each of the title's upscales (`crate::modules::fidelityfx`).
static UPSCALER: AtomicU32 = AtomicU32::new(AS_ENVIRONMENT);
const AS_ENVIRONMENT: u32 = u32::MAX;

/// The scaler the settings ask for, if they ask for one: `None` leaves
/// what `WINMAC_FIDELITYFX_METALFX` says.
pub fn upscaler_asked() -> Option<u32> {
    match UPSCALER.load(Ordering::Relaxed) {
        AS_ENVIRONMENT => None,
        v => Some(v),
    }
}

/// How the FidelityFX stand-in stands, for the menu.
fn upscaler_status() -> String {
    #[cfg(windows)]
    {
        crate::modules::fidelityfx::metalfx_status()
    }
    #[cfg(not(windows))]
    {
        String::new()
    }
}

/// Gives the layer an option's value (`None`: its default, what the
/// option's environment variable says).
fn ours(target: Target, value: Option<f64>) {
    use winmac_gpu::live::{self, Live};
    let number = value.map(|v| v as u32);
    match target {
        Target::Upscaler => UPSCALER.store(number.unwrap_or(AS_ENVIRONMENT), Ordering::Relaxed),
        Target::FrameGeneration => live::ask(Live::FrameGeneration, number),
        Target::FrameGenerationClean => live::ask(Live::FrameGenerationClean, number),
        Target::PresentFilter => live::ask(Live::PresentFilter, number),
        Target::FrameCounter => live::ask(Live::FrameCounter, number),
        Target::Control(control) => crate::modules::gameinput::controls::set(control, value),
    }
}

/// How an option stands, where it can say: a line for the menu, empty
/// with nothing to say.
fn ours_status(target: Target) -> String {
    use winmac_gpu::live::{self, Live};
    match target {
        Target::Upscaler => upscaler_status(),
        Target::FrameGeneration => match live::state(Live::FrameGeneration) {
            Some((_, false)) => "Not on this Mac: MetalFX frame interpolation needs macOS 26.".to_owned(),
            Some((1, true)) => "On: needs the temporal upscaler, and shows while the world is drawn.".to_owned(),
            Some((_, true)) => "Off.".to_owned(),
            None => String::new(),
        },
        Target::FrameGenerationClean => match live::state(Live::FrameGenerationClean) {
            Some((1, _)) => "On.".to_owned(),
            Some(_) => "Off: the title's motion vectors as they are, and a fixed camera.".to_owned(),
            None => String::new(),
        },
        Target::PresentFilter => match live::state(Live::PresentFilter) {
            Some((0, _)) => "Nearest texel.".to_owned(),
            Some((1, _)) => "Linear.".to_owned(),
            Some((_, _)) => "MetalFX spatial, where the window is larger than the picture.".to_owned(),
            None => String::new(),
        },
        Target::Control(control) => crate::modules::gameinput::controls::status(control),
        Target::FrameCounter => String::new(),
    }
}

/// Moves option `key` `by` choices along, as the menu would (written to the file, in effect at once); from
/// default it starts at 1x. False if there is no settings file in this run.
pub(crate) fn step(key: &str, by: isize) -> bool {
    let mut guard = state();
    let Some(s) = guard.as_mut() else {
        return false;
    };
    let Some(o) = s.opts.iter().position(|o| o.def.key == key) else {
        return false;
    };
    let choices = s.opts[o].def.choices;
    let from = s.opts[o].wanted.or_else(|| choices.iter().position(|c| (c.value - 1.0).abs() < 1e-4)).unwrap_or(0);
    let to = from.saturating_add_signed(by).min(choices.len() - 1);
    menu::change(s, o, Some(to));
    true
}

/// Writes the file's text, through a new file put in its place.
fn save(path: &Path, text: &str) -> std::io::Result<()> {
    let new = path.with_extension("ini.new");
    std::fs::write(&new, text)?;
    std::fs::rename(&new, path)
}

/// Reads the settings file at `path`, writing it with its defaults first
/// if there is none, and says in the log what it changes. Call before the
/// title runs. `drawn` says whether this run's backend draws the menu's
/// panel (the native Metal one does, `winmac_gpu::overlay`); where none is
/// drawn the menu's key does nothing, and the file alone sets the options.
pub fn load(path: PathBuf, drawn: bool) {
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let text = file::default_text();
            match save(&path, &text) {
                Ok(()) => println!("settings       {} written with its defaults", path.display()),
                Err(e) => tracing::warn!("settings: {} not written ({e}), the defaults are used", path.display()),
            }
            text
        }
        Err(e) => {
            tracing::warn!("settings: {} not read ({e}), the defaults are used", path.display());
            String::new()
        }
    };
    let file = file::File::parse(&text);
    let mut opts: Vec<Opt> = SETTINGS.iter().map(|def| Opt { def, wanted: None }).collect();
    for line in file.strays() {
        tracing::warn!("settings: {} line {line}: not a `key = value` line, ignored", path.display());
    }
    for e in file.entries() {
        let Some(o) = opts.iter_mut().find(|o| o.def.key == e.key) else {
            // Keys of older versions (the title's own settings) are left in
            // the file and not used.
            tracing::info!("settings: {} line {}: `{}` is not an option of this version, ignored", path.display(), e.line, e.key);
            continue;
        };
        match parse(o.def, e.value) {
            Some(pick) => o.wanted = pick,
            None => tracing::warn!(
                "settings: {} line {}: `{}` is not a value of {} ({}), ignored",
                path.display(),
                e.line,
                e.value,
                e.key,
                file::values(o.def)
            ),
        }
    }
    // The launcher also supplies defaults. Only explicit switches override
    // the saved choice for this launch. Keep the file and live menu editable.
    for o in &mut opts {
        o.wanted = launch_pick(o.def.target, o.wanted, |key| std::env::var(key).as_deref() == Ok("1"));
        ours(o.def.target, o.written());
    }
    let set: Vec<String> = opts
        .iter()
        .filter(|o| o.wanted.is_some())
        .map(|o| format!("{}={}", o.def.key, o.text(o.wanted)))
        .collect();
    println!(
        "settings       {}: {}",
        path.display(),
        if set.is_empty() {
            "every option at default (the launcher's)".to_owned()
        } else {
            format!("{} of {} options set: {}", set.len(), opts.len(), set.join(", "))
        }
    );
    *state() = Some(State { path, file, opts, menu: menu::Menu::default(), drawn });
}
