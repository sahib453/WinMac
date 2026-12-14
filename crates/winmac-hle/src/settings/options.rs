//! The layer's own options the settings file and the menu over the game
//! offer (`crate::settings`): the native Metal backend's picture options
//! and the mouse. Each left at default is as its environment variable
//! says, which the launcher sets (`WINMAC_FIDELITYFX_METALFX`,
//! `WINMAC_METALFX_FG`, `WINMAC_METALFX_FG_CLEAN`,
//! `WINMAC_METAL_PRESENT_FILTER`, `WINMAC_METAL_FPS_OVERLAY`,
//! `WINMAC_MOUSE_SENS`). None of them is a setting of the title's.

/// What an option sets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// Which scaler answers the title's FidelityFX upscaler on the native
    /// Metal backend (`crate::modules::fidelityfx`): 0 MetalFX temporal,
    /// 1 MetalFX spatial, 2 bilinear.
    Upscaler,
    /// MetalFX frame interpolation at the present (`winmac_gpu::live`):
    /// 0 off, 1 a picture made between every two of the title's.
    FrameGeneration,
    /// Frame interpolation's motion vectors mended (`winmac_gpu::live`):
    /// 0 off, 1 on.
    FrameGenerationClean,
    /// How the title's output is scaled to the window (`winmac_gpu::live`):
    /// 0 nearest, 1 linear, 2 MetalFX spatial.
    PresentFilter,
    /// The frame-rate counter in the window's corner (`winmac_gpu::live`):
    /// 0 off, 1 on.
    FrameCounter,
    /// The counter's corner (`winmac_gpu::live`): 0 top left, 1 top right.
    CounterCorner,
    /// The counter's opacity in percent (`winmac_gpu::live`).
    CounterOpacity,
    /// One of the mouse controls (`crate::modules::gameinput`, its
    /// `controls`; the Controls page).
    Control(Control),
}

/// The controls the Controls page sets (`crate::modules::gameinput`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Control {
    /// The mouse look's speed (`WINMAC_MOUSE_SENS`).
    MouseSpeed,
    /// The look's speed while aiming, over the mouse look's (`controls.ini` `ads_sensitivity`).
    AimSpeed,
    /// `controls.ini` `invert_y`.
    InvertY,
    /// The scroll wheel zooms while aiming (`controls.ini` `scroll_zoom`).
    ScrollZoom,
    /// `controls.ini` `wheel_invert`.
    WheelInvert,
    /// `controls.ini` `keyboard_driving`.
    KeyboardDriving,
    /// `controls.ini` `vehicle_auto_center`.
    AutoCenter,
    /// The mouse flies and I / J / K / L do nothing, or the other way (`controls.ini` `flight_mouse`).
    FlightMouse,
    /// The left button also presses the fight button with no weapon out (`controls.ini` `lmb_melee`).
    ClickFights,
}

/// When a changed value takes effect.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum When {
    /// While the title runs.
    Now,
}

/// The page of the menu and the section of the file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Page {
    /// The native Metal backend's picture options.
    Picture,
    /// The mouse.
    Controls,
}

/// One value offered: its text in the file and the menu, and the number
/// stored (as its [`Target`] says).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Choice {
    pub text: &'static str,
    pub value: f64,
}

/// One option of the file and the menu.
#[derive(Debug, Clone, Copy)]
pub struct Setting {
    /// The file's key.
    pub key: &'static str,
    pub page: Page,
    pub label: &'static str,
    /// What it does, in one line.
    pub about: &'static str,
    pub target: Target,
    pub choices: &'static [Choice],
    pub when: When,
}

const fn c(text: &'static str, value: f64) -> Choice {
    Choice { text, value }
}

const SWITCH: &[Choice] = &[c("off", 0.0), c("on", 1.0)];

/// Every option, in the file's and the menu's order.
pub const SETTINGS: &[Setting] = &[
    Setting {
        key: "upscaler",
        page: Page::Picture,
        label: "Upscaler (MetalFX)",
        about: "What stands in for the title's FidelityFX upscaler: MetalFX temporal (sharpest, and what frame generation needs), MetalFX spatial, or bilinear.",
        target: Target::Upscaler,
        choices: &[c("temporal", 0.0), c("spatial", 1.0), c("bilinear", 2.0)],
        when: When::Now,
    },
    Setting {
        key: "frame_generation",
        page: Page::Picture,
        label: "Frame generation",
        about: "MetalFX frame interpolation: a picture made between every two of the title's, so the window shows twice its rate. Needs the temporal upscaler.",
        target: Target::FrameGeneration,
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "frame_generation_cleanup",
        page: Page::Picture,
        label: "FG motion clean-up",
        about: "Frame generation gets mended motion vectors and the title's real camera: meant to lessen the flicker around moving objects.",
        target: Target::FrameGenerationClean,
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "present_filter",
        page: Page::Picture,
        label: "Window scaling",
        about: "How the title's picture is scaled to the window: nearest texel, linear, or MetalFX spatial (only where the window is larger than the picture).",
        target: Target::PresentFilter,
        choices: &[c("nearest", 0.0), c("linear", 1.0), c("metalfx", 2.0)],
        when: When::Now,
    },
    Setting {
        key: "frame_counter",
        page: Page::Picture,
        label: "Frame-rate counter",
        about: "The counter in the window's corner (Counter corner picks which), all of it: the frame rate and frame time (with frame generation making frames, the rate shown, marked FG), the Mac's CPU and the program's memory, and while shaders are being made, how many are left and done.",
        target: Target::FrameCounter,
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "counter_corner",
        page: Page::Picture,
        label: "Counter corner",
        about: "Where the frame-rate counter sits: the top left or the top right corner of the window.",
        target: Target::CounterCorner,
        choices: &[c("top left", 0.0), c("top right", 1.0)],
        when: When::Now,
    },
    Setting {
        key: "counter_opacity",
        page: Page::Picture,
        label: "Counter opacity",
        about: "How solid the frame-rate counter is drawn: 100% fully, lower lets the game show through.",
        target: Target::CounterOpacity,
        choices: &[c("25%", 25.0), c("40%", 40.0), c("60%", 60.0), c("80%", 80.0), c("100%", 100.0)],
        when: When::Now,
    },
    Setting {
        key: "mouse_speed",
        page: Page::Controls,
        label: "Mouse look speed",
        about: "How fast the camera turns with the mouse or the trackpad. The [ and ] keys step it in play.",
        target: Target::Control(Control::MouseSpeed),
        choices: &[c("0.1x", 0.1), c("0.25x", 0.25), c("0.5x", 0.5), c("0.75x", 0.75), c("1x", 1.0), c("1.25x", 1.25), c("1.5x", 1.5), c("2x", 2.0), c("3x", 3.0)],
        when: When::Now,
    },
    Setting {
        key: "aim_speed",
        page: Page::Controls,
        label: "Aim speed",
        about: "The mouse look's speed while aiming, over the mouse look speed.",
        target: Target::Control(Control::AimSpeed),
        choices: &[c("0.25x", 0.25), c("0.5x", 0.5), c("0.75x", 0.75), c("1x", 1.0), c("1.25x", 1.25), c("1.5x", 1.5)],
        when: When::Now,
    },
    Setting {
        key: "scroll_zoom",
        page: Page::Controls,
        label: "Scroll to zoom when aiming",
        about: "Holding aim, the scroll wheel zooms in and out in place of changing weapons.",
        target: Target::Control(Control::ScrollZoom),
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "invert_y",
        page: Page::Controls,
        label: "Invert mouse up / down",
        about: "Mouse up looks down.",
        target: Target::Control(Control::InvertY),
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "wheel_invert",
        page: Page::Controls,
        label: "Reverse scroll wheel",
        about: "The scroll wheel's two directions swapped, for zoom and for changing weapons.",
        target: Target::Control(Control::WheelInvert),
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "keyboard_driving",
        page: Page::Controls,
        label: "Driving keys",
        about: "At the wheel, W / S are gas and brake and the left button shoots.",
        target: Target::Control(Control::KeyboardDriving),
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "vehicle_auto_center",
        page: Page::Controls,
        label: "Vehicle camera re-centres",
        about: "Off: in a vehicle the camera stays where you left it.",
        target: Target::Control(Control::AutoCenter),
        choices: SWITCH,
        when: When::Now,
    },
    Setting {
        key: "flying",
        page: Page::Controls,
        label: "Fly the plane with",
        about: "mouse: pull it down to climb, push to dive, sideways to roll; Alt held looks around; I J K L do nothing. keys: I J K L fly and move the camera.",
        target: Target::Control(Control::FlightMouse),
        choices: &[c("keys", 0.0), c("mouse", 1.0)],
        when: When::Now,
    },
    Setting {
        key: "click_fights",
        page: Page::Controls,
        label: "Left click fights",
        about: "With no weapon out, the left button also presses X, the fight button.",
        target: Target::Control(Control::ClickFights),
        choices: SWITCH,
        when: When::Now,
    },
];
