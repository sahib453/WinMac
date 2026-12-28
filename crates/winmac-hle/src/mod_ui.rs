//! Serialized native mod UI callbacks and input capture, independent of DXGI.

use std::sync::{
    Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::time::Instant;
pub use winmac_gpu::mod_ui::Callback;
pub use winmac_gpu::mod_ui::{Capture, CaptureCallback};
use winmac_gpu::{
    mod_ui::{self, CAPTURE, Frame, Input, OPEN, SUSPENDED, UNCHANGED, Validator},
    overlay,
};

static REGISTERED: AtomicBool = AtomicBool::new(false);
static MENU: Mutex<Option<Menu>> = Mutex::new(None);

struct Menu {
    callback: Callback,
    capture_callback: Option<CaptureCallback>,
    validator: Validator,
    capture: bool,
    cursor: bool,
    mouse_linger: u32,
    refreshed: Instant,
    error: Option<String>,
}

/// # Safety
/// The callback and its returned buffers must follow WinMacModUiV1, remain
/// loaded until exit, never unwind, and never reenter GameInput or this module.
pub unsafe fn register(
    callback: Callback,
    capture_callback: Option<CaptureCallback>,
) -> Result<(), &'static str> {
    if !std::env::var("WINMAC_GPU").is_ok_and(|v| v == "metal") {
        return Err("native mod UI requires WINMAC_GPU=metal");
    }
    let mut menu = MENU.lock().unwrap_or_else(|e| e.into_inner());
    if menu.is_some() {
        return Err("only one native mod UI is supported");
    }
    *menu = Some(Menu {
        callback,
        capture_callback,
        validator: Validator::default(),
        capture: false,
        cursor: false,
        mouse_linger: 0,
        refreshed: Instant::now(),
        error: None,
    });
    REGISTERED.store(true, Ordering::Release);
    tracing::info!(
        "native mod UI registered; plugin owns its configured keyboard/controller bindings"
    );
    Ok(())
}

pub fn registered() -> bool {
    REGISTERED.load(Ordering::Acquire)
}

impl Menu {
    fn frame(&mut self, input: &mut Input, settings_taken: bool) -> Result<Frame, String> {
        if settings_taken {
            input.flags |= SUSPENDED;
        }
        if self.capture_callback.is_some() {
            input.flags |= 8;
        }
        let mut frame = Frame::default();
        // SAFETY: callers hold the provider lock until all buffers are copied.
        if unsafe { (self.callback)(input, &mut frame) } == 0 {
            let end = frame
                .error
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(frame.error.len());
            return Err(format!(
                "WinMacModUiV1 failed: {}",
                String::from_utf8_lossy(&frame.error[..end])
            ));
        }
        // SAFETY: the registered provider keeps buffers readable while its lock is held.
        unsafe { self.validator.validate(&frame) }.map_err(str::to_owned)?;
        self.capture = frame.flags & OPEN != 0;
        Ok(frame)
    }

    fn mask(&mut self, input: &Input) -> Result<Capture, String> {
        let mut mask = Capture::default();
        if let Some(callback) = self.capture_callback {
            // SAFETY: the optional callback shares the provider's lifetime and serialization.
            if unsafe { callback(input, &mut mask) } == 0 {
                return Err("WinMacModCaptureV1 failed".into());
            }
            mask.validate().map_err(str::to_owned)?;
            self.mouse_linger = (self.mouse_linger | mask.mouse_buttons) & input.mouse_buttons;
            mask.mouse_buttons |= self.mouse_linger;
            self.cursor = mask.flags & 1 != 0;
        } else {
            self.cursor = self.capture;
        }
        Ok(mask)
    }
}

pub fn input(mut input: Input, settings_taken: bool) -> (bool, Capture) {
    if !registered() {
        return (settings_taken, Capture::default());
    }
    let mut menu = MENU.lock().unwrap_or_else(|e| e.into_inner());
    let menu = menu.as_mut().expect("registered UI");
    if menu.error.is_some() {
        return (settings_taken, Capture::default());
    }
    let was_open = menu.capture;
    let result = (|| -> Result<(bool, Capture), String> {
        mod_ui::poll(&mut input, menu.cursor)?;
        let now = Instant::now();
        input.dt = now
            .saturating_duration_since(menu.refreshed)
            .as_secs_f32()
            .clamp(f32::EPSILON, 0.1);
        menu.refreshed = now;
        let frame = menu.frame(&mut input, settings_taken)?;
        let mask = menu.mask(&input)?;
        if frame.flags & UNCHANGED == 0 || was_open != menu.capture {
            // SAFETY: frame validated above; no next callback can invalidate it under this lock.
            unsafe { mod_ui::submit(&input, &frame, menu.cursor) }?;
        }
        Ok((settings_taken || frame.flags & CAPTURE != 0, mask))
    })();
    match result {
        Ok(taken) => taken,
        Err(error) => {
            tracing::error!(%error, "native mod UI disabled");
            let closed = Frame::default();
            // SAFETY: this empty frame has no plugin buffers to dereference.
            if let Err(hide_error) = unsafe { mod_ui::submit(&input, &closed, false) } {
                tracing::error!(%hide_error, "could not clear native mod UI");
            }
            menu.capture = false;
            menu.cursor = false;
            menu.error = Some(error.clone());
            overlay::show(overlay::Panel {
                columns: 76,
                rows: vec![overlay::Row {
                    band: overlay::Band::Title,
                    spans: vec![overlay::Span {
                        column: 1,
                        text: format!("Mod UI disabled: {error}"),
                        tone: overlay::Tone::Heading,
                    }],
                }],
            });
            (settings_taken || was_open, Capture::default())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "system" fn provider(input: *const Input, frame: *mut Frame) -> i32 {
        let input = unsafe { &*input };
        let frame = unsafe { &mut *frame };
        frame.flags = if input.flags & SUSPENDED == 0 {
            OPEN | CAPTURE
        } else {
            CAPTURE
        };
        1
    }

    fn menu(callback: Callback) -> Menu {
        Menu {
            callback,
            capture_callback: None,
            validator: Validator::default(),
            capture: false,
            cursor: false,
            mouse_linger: 0,
            refreshed: Instant::now(),
            error: None,
        }
    }

    #[test]
    fn native_capture_cursor_and_mouse_release_are_independent_of_visible_hud() {
        unsafe extern "system" fn capture(input: *const Input, out: *mut Capture) -> i32 {
            let (input, out) = unsafe { (&*input, &mut *out) };
            if input.keys[1] != 0 {
                out.flags = 1;
                out.mouse_buttons = 31;
            }
            1
        }
        let mut menu = menu(provider);
        menu.capture_callback = Some(capture);
        let mut input = Input::default();
        menu.frame(&mut input, false).unwrap();
        assert_ne!(input.flags & 8, 0);
        menu.mask(&input).unwrap();
        assert!(menu.capture && !menu.cursor);
        input.keys[1] = 1;
        input.mouse_buttons = 1;
        assert_eq!(menu.mask(&input).unwrap().mouse_buttons, 31);
        assert!(menu.cursor);
        input.keys[1] = 0;
        assert_eq!(menu.mask(&input).unwrap().mouse_buttons, 1);
        assert!(!menu.cursor);
        input.mouse_buttons = 0;
        assert_eq!(menu.mask(&input).unwrap().mouse_buttons, 0);
    }
    #[test]
    fn settings_suspends_ui_but_captures_the_closing_poll() {
        let mut menu = menu(provider);
        let mut input = Input::default();
        assert_eq!(menu.frame(&mut input, false).unwrap().flags, OPEN | CAPTURE);
        assert!(menu.capture);
        assert_eq!(menu.frame(&mut input, true).unwrap().flags, CAPTURE);
        assert!(!menu.capture);
        assert_ne!(input.flags & SUSPENDED, 0);
    }

    #[test]
    fn callback_failure_and_malformed_draws_are_explicit_errors() {
        unsafe extern "system" fn fails(_: *const Input, out: *mut Frame) -> i32 {
            let frame = unsafe { &mut *out };
            frame.error[..6].copy_from_slice(b"failed");
            0
        }
        assert!(
            menu(fails)
                .frame(&mut Input::default(), false)
                .err()
                .unwrap()
                .contains("failed")
        );
        unsafe extern "system" fn malformed(_: *const Input, out: *mut Frame) -> i32 {
            unsafe {
                (*out).vertex_count = 1_000_001;
            }
            1
        }
        assert!(menu(malformed).frame(&mut Input::default(), false).is_err());
    }
}
