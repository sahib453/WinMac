//! The title's life cycle. A console title is never told it is closing:
//! quitting it or launching a new game first constrains it (its
//! constrained-change routines run), then suspends it (its suspend routines
//! run, and it has a second to save) and then ends the process. Closing the
//! title's window does the same here; a new launch then starts `winmac`
//! again, which waits for this process to be gone.
#![allow(non_snake_case)]
#![allow(clippy::not_unsafe_ptr_arg_deref)]
#![allow(clippy::too_many_arguments)]

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use windows_sys::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, TerminateProcess};
use windows_sys::Win32::UI::WindowsAndMessaging::{self as wm, HMENU};
use windows_sys::core::{PCSTR, PCWSTR, w};

use crate::{HleModule, display_mode, display_target, hle_export};

/// A suspend routine (`quiesced`) or a constrained-change routine
/// (`constrained`): both take a flag and the title's context.
type Routine = extern "system" fn(flag: u8, context: *mut c_void);

/// Registration id, routine and context.
type Registration = (usize, Routine, usize);

/// Each suspend routine.
static ROUTINES: Mutex<Vec<Registration>> = Mutex::new(Vec::new());

/// Each constrained-change routine.
static CONSTRAINED: Mutex<Vec<Registration>> = Mutex::new(Vec::new());

fn routines() -> MutexGuard<'static, Vec<Registration>> {
    ROUTINES.lock().unwrap_or_else(|e| e.into_inner())
}

fn constrained() -> MutexGuard<'static, Vec<Registration>> {
    CONSTRAINED.lock().unwrap_or_else(|e| e.into_inner())
}

/// How long the console lets suspend routines run before it ends the title.
const SUSPEND_DEADLINE: Duration = Duration::from_secs(1);

const ERROR_INVALID_PARAMETER: u32 = 87;

/// Adds `routine` to `list` and writes its registration id.
fn register(
    mut list: MutexGuard<'static, Vec<Registration>>,
    routine: Option<Routine>,
    context: *mut c_void,
    registration: *mut usize,
) -> u32 {
    let Some(routine) = routine else {
        return ERROR_INVALID_PARAMETER;
    };
    if registration.is_null() {
        return ERROR_INVALID_PARAMETER;
    }
    static NEXT: AtomicUsize = AtomicUsize::new(1);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    list.push((id, routine, context as usize));
    // SAFETY: checked non-null; the title passes room for its registration.
    unsafe { registration.write(id) };
    0
}

pub extern "system" fn RegisterAppStateChangeNotification(
    routine: Option<Routine>,
    context: *mut c_void,
    registration: *mut usize,
) -> u32 {
    register(routines(), routine, context, registration)
}

pub extern "system" fn UnregisterAppStateChangeNotification(registration: usize) {
    routines().retain(|&(id, ..)| id != registration);
}

/// The host's own version never calls the routine (a desktop app is never
/// constrained), so a title waiting for it would never suspend.
pub extern "system" fn RegisterAppConstrainedChangeNotification(
    routine: Option<Routine>,
    context: *mut c_void,
    registration: *mut usize,
) -> u32 {
    register(constrained(), routine, context, registration)
}

pub extern "system" fn UnregisterAppConstrainedChangeNotification(registration: usize) {
    constrained().retain(|&(id, ..)| id != registration);
}

/// The window procedure a title window had before ours.
const TITLE_PROC: PCWSTR = w!("winmac.wndproc");

/// The stand-in window shown for a title window (a property of the title's).
const STAND_IN: PCWSTR = w!("winmac.standin");

// The window the player sees is never the title's. A title makes its window
// on one of its own threads and reads its messages only when that thread
// gets round to it, which in a slow frame or a load is seconds apart; the
// system then shows the busy cursor over the window, and a click turns it
// into a "Not responding" ghost. So a top-level title window is made
// message-only (never shown), and a WinMac window with the title's style
// and (fitted) size is shown in its place, owned by a thread of ours that
// does nothing but read its messages. The title loses nothing: its input
// comes from GameInput (polled, not window messages), and frames are
// presented to the visible window of the process, the stand-in.

pub extern "system" fn CreateWindowExW(
    ex_style: u32,
    class: PCWSTR,
    name: PCWSTR,
    style: u32,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    parent: HWND,
    menu: HMENU,
    instance: HINSTANCE,
    param: *const c_void,
) -> HWND {
    let top = parent.is_null();
    // SAFETY: the title's own arguments, forwarded (a top-level window
    // made message-only).
    let hwnd = unsafe {
        wm::CreateWindowExW(
            ex_style,
            class,
            name,
            style,
            x,
            y,
            width,
            height,
            if top { wm::HWND_MESSAGE } else { parent },
            menu,
            instance,
            param,
        )
    };
    hook(hwnd);
    if top {
        stand_in(hwnd, ex_style, style, x, y, width, height);
    }
    hwnd
}

/// See [`CreateWindowExW`].
pub extern "system" fn CreateWindowExA(
    ex_style: u32,
    class: PCSTR,
    name: PCSTR,
    style: u32,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    parent: HWND,
    menu: HMENU,
    instance: HINSTANCE,
    param: *const c_void,
) -> HWND {
    let top = parent.is_null();
    // SAFETY: the title's own arguments, forwarded (a top-level window
    // made message-only).
    let hwnd = unsafe {
        wm::CreateWindowExA(
            ex_style,
            class,
            name,
            style,
            x,
            y,
            width,
            height,
            if top { wm::HWND_MESSAGE } else { parent },
            menu,
            instance,
            param,
        )
    };
    hook(hwnd);
    if top {
        stand_in(hwnd, ex_style, style, x, y, width, height);
    }
    hwnd
}

/// A console title sizes its window to its render target (the
/// title: 3840x2160 on a Series X), which can exceed the host's screen.
/// A top-level window larger than the work area is shrunk to fit, keeping
/// its proportions, and centred; what it shows is scaled to it (the swap
/// chain stretches). `WINMAC_WINDOW_MAX=WIDTHxHEIGHT` applies a smaller
/// limit without changing the title's render targets.
fn fit(parent: HWND, x: i32, y: i32, width: i32, height: i32) -> (i32, i32, i32, i32) {
    let mut area = RECT::default();
    // SAFETY: `area` receives the primary monitor's work area.
    let known =
        unsafe { wm::SystemParametersInfoW(wm::SPI_GETWORKAREA, 0, (&raw mut area).cast(), 0) };
    let limit = window_limit();
    let fitted = fit_with_limit(&area, width, height, limit);
    if !parent.is_null() || known == 0 || fitted == (width, height) {
        return (x, y, width, height);
    }
    tracing::info!(width, height, to = ?fitted, ?limit, "title window fitted to the screen");
    let (w, h) = fitted;
    let left = area.left + (area.right - area.left - w) / 2;
    let top = area.top + (area.bottom - area.top - h) / 2;
    (left, top, w, h)
}

fn parse_window_limit(value: &str) -> Option<(i32, i32)> {
    let (width, height) = value.trim().split_once(['x', 'X'])?;
    let (width, height) = (width.trim().parse().ok()?, height.trim().parse().ok()?);
    (width > 0 && height > 0).then_some((width, height))
}

fn window_limit() -> Option<(i32, i32)> {
    static LIMIT: std::sync::OnceLock<Option<(i32, i32)>> = std::sync::OnceLock::new();
    *LIMIT.get_or_init(|| {
        let value = std::env::var_os("WINMAC_WINDOW_MAX")?;
        let parsed = value.to_str().and_then(parse_window_limit);
        if parsed.is_none() {
            tracing::warn!(
                ?value,
                "ignoring invalid WINMAC_WINDOW_MAX; expected positive WIDTHxHEIGHT"
            );
        }
        parsed
    })
}

fn fit_with_limit(area: &RECT, width: i32, height: i32, limit: Option<(i32, i32)>) -> (i32, i32) {
    let Some((max_width, max_height)) = limit else {
        return fit_into(area, width, height);
    };
    let bounded = RECT {
        left: 0,
        top: 0,
        right: (area.right - area.left).min(max_width),
        bottom: (area.bottom - area.top).min(max_height),
    };
    fit_into(&bounded, width, height)
}

/// `width` x `height` scaled down to fit `area`, or unchanged if it fits
/// (or is `CW_USEDEFAULT`).
fn fit_into(area: &RECT, width: i32, height: i32) -> (i32, i32) {
    let (aw, ah) = (area.right - area.left, area.bottom - area.top);
    if width <= 0 || height <= 0 || aw <= 0 || ah <= 0 || (width <= aw && height <= ah) {
        return (width, height);
    }
    let scale = f64::min(
        f64::from(aw) / f64::from(width),
        f64::from(ah) / f64::from(height),
    );
    (
        (f64::from(width) * scale) as i32,
        (f64::from(height) * scale) as i32,
    )
}

/// Shows a stand-in for the top-level title window `title` (see
/// [`STAND_IN`]); `ShowWindow` on `title` then shows or hides the stand-in.
fn stand_in(title: HWND, ex_style: u32, style: u32, x: i32, y: i32, width: i32, height: i32) {
    if title.is_null() {
        return;
    }
    let (x, y, width, height) = if secondary_asked() {
        let Some(area) = secondary_work_area() else {
            tracing::error!(
                "secondary display unavailable or ambiguous; refusing to show title window"
            );
            return;
        };
        let (w, h) = fit_with_limit(&area, width, height, window_limit());
        if w <= 0 || h <= 0 || w > area.right - area.left || h > area.bottom - area.top {
            tracing::error!("title window has no usable size for secondary display");
            return;
        }
        (
            area.left + (area.right - area.left - w) / 2,
            area.top + (area.bottom - area.top - h) / 2,
            w,
            h,
        )
    } else if let Some(placed) = preferred_placement(width, height) {
        placed
    } else {
        fit(std::ptr::null_mut(), x, y, width, height)
    };
    // SAFETY: this thread just created the title window.
    let icon = unsafe { wm::GetClassLongPtrW(title, wm::GCLP_HICON) };
    // macOS offers its own full screen only to a resizable window
    // (`crate::display_mode`); the client area keeps the title's size.
    let (style, (width, height)) = if display_mode::resizable() {
        let capable = display_mode::native_capable_style(style);
        (capable, grown_for(ex_style, style, capable, width, height))
    } else {
        (style, (width, height))
    };
    tracing::info!(
        style = format_args!("{style:#x}"),
        ex_style = format_args!("{ex_style:#x}"),
        resizable = style & wm::WS_THICKFRAME != 0,
        "stand-in window style"
    );
    let (sender, receiver) = std::sync::mpsc::channel();
    let spawned = std::thread::Builder::new()
        .name("winmac-window".into())
        .spawn(move || {
            let window = make_stand_in(ex_style, style, (x, y, width, height), icon);
            STAND_IN_WINDOW.store(window as usize, Ordering::Release);
            let _ = sender.send(window as usize);
            if !window.is_null() {
                pump();
            }
        });
    let window = match spawned {
        Ok(_) => receiver.recv().unwrap_or(0) as HWND,
        Err(_) => std::ptr::null_mut(),
    };
    if window.is_null() {
        tracing::warn!("no stand-in window; the title's own window is not shown");
        return;
    }
    // SAFETY: the title's window, on the thread that made it.
    unsafe { wm::SetPropW(title, STAND_IN, window) };
}

/// The display the preference chooses now (`crate::display_target`), with its whole area and work area in desktop
/// coordinates. The whole area is the bridge's (CoreGraphics' points are Wine's desktop coordinates); Wine's work area
/// (without the menu bar and Dock) is used when Wine's monitor there has the same rectangle, which it may not yet
/// while Wine is still taking a display change in.
fn preferred_display() -> Option<(display_target::Screen, RECT, RECT)> {
    if !display_target::enabled() {
        return None;
    }
    let screens = crate::settings::screens_now()?;
    let target = display_target::choose(&display_target::preference(), &screens)?.clone();
    let (x, y) = target.rect.center();
    let r = target.rect;
    let whole = RECT { left: r.left, top: r.top, right: r.right, bottom: r.bottom };
    let work = match monitor_at(x, y) {
        Some((monitor, work)) if same_rect(&monitor, &whole) => work,
        _ => whole,
    };
    Some((target, whole, work))
}

fn same_rect(a: &RECT, b: &RECT) -> bool {
    (a.left, a.top, a.right, a.bottom) == (b.left, b.top, b.right, b.bottom)
}

/// The game window's first place with `WINMAC_DISPLAY_FOLLOW=1`: centred on the preferred display's work area, the
/// size fitted to it. A borderless start then covers that display.
fn preferred_placement(width: i32, height: i32) -> Option<(i32, i32, i32, i32)> {
    if width <= 0 || height <= 0 {
        // CW_USEDEFAULT: the system places and sizes it; borderless covers the preferred display all the same.
        return None;
    }
    let (target, _, area) = preferred_display()?;
    let (w, h) = fit_with_limit(&area, width, height, window_limit());
    if w <= 0 || h <= 0 {
        return None;
    }
    display_target::with_follower(|f| f.settle(&target));
    let _ = display_target::take_pending();
    tracing::info!(
        display = %target.describe(),
        preference = %display_target::preference().token(),
        "display: the game window starts on its preferred display"
    );
    Some((area.left + (area.right - area.left - w) / 2, area.top + (area.bottom - area.top - h) / 2, w, h))
}

/// Wine's monitor at a desktop point: its whole area and its work area.
fn monitor_at(x: i32, y: i32) -> Option<(RECT, RECT)> {
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MONITOR_DEFAULTTONULL, MONITORINFO, MonitorFromPoint,
    };
    // SAFETY: plain queries; the output struct is live.
    unsafe {
        let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONULL);
        if monitor.is_null() {
            return None;
        }
        let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
        (GetMonitorInfoW(monitor, &mut info) != 0).then_some((info.rcMonitor, info.rcWork))
    }
}

/// Whether `WINMAC_WINDOW_SECONDARY` asks for a display: `1` (the only
/// non-primary one) or `x,y` (the one holding that desktop point).
pub fn secondary_asked() -> bool {
    std::env::var("WINMAC_WINDOW_SECONDARY")
        .is_ok_and(|v| v == "1" || secondary_point(&v).is_some())
}

/// `x,y` as a desktop point.
fn secondary_point(v: &str) -> Option<(i32, i32)> {
    let (x, y) = v.split_once(',')?;
    Some((x.trim().parse().ok()?, y.trim().parse().ok()?))
}

/// The work area of the display `WINMAC_WINDOW_SECONDARY=x,y` names, or
/// none if no display holds that point.
fn work_area_at(x: i32, y: i32) -> Option<RECT> {
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MONITOR_DEFAULTTONULL, MONITORINFO, MonitorFromPoint,
    };
    // SAFETY: plain queries; the output struct is live.
    unsafe {
        let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONULL);
        if monitor.is_null() {
            return None;
        }
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        (GetMonitorInfoW(monitor, &mut info) != 0).then_some(info.rcWork)
    }
}

/// Select the display `WINMAC_WINDOW_SECONDARY` asks for: with `x,y` the
/// one holding that point (for layouts with several extra displays), else
/// exactly one non-primary monitor, or refuse an ambiguous layout.
fn secondary_work_area() -> Option<RECT> {
    if let Some((x, y)) = std::env::var("WINMAC_WINDOW_SECONDARY")
        .ok()
        .as_deref()
        .and_then(secondary_point)
    {
        return work_area_at(x, y);
    }
    use windows_sys::Win32::Graphics::Gdi::{
        EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO,
    };
    unsafe extern "system" fn collect(
        monitor: HMONITOR,
        _: HDC,
        _: *mut RECT,
        data: LPARAM,
    ) -> i32 {
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        // SAFETY: the callback receives a monitor from the OS and a live output struct.
        if unsafe { GetMonitorInfoW(monitor, &mut info) } == 0 {
            // SAFETY: data points to the callback's live collection.
            unsafe { &mut *(data as *mut Vec<Option<RECT>>) }.push(None);
        } else if info.dwFlags & wm::MONITORINFOF_PRIMARY == 0 {
            // SAFETY: data points to the callback's live collection.
            unsafe { &mut *(data as *mut Vec<Option<RECT>>) }.push(Some(info.rcWork));
        }
        1
    }
    let mut areas: Vec<Option<RECT>> = Vec::new();
    // SAFETY: the synchronous enumeration passes our live collection to collect.
    let ok = unsafe {
        EnumDisplayMonitors(
            std::ptr::null_mut(),
            std::ptr::null(),
            Some(collect),
            (&raw mut areas) as LPARAM,
        )
    };
    if ok == 0 || areas.len() != 1 {
        return None;
    }
    areas.pop().flatten()
}

/// The stand-in window for `stand_in`, on the calling thread.
fn make_stand_in(
    ex_style: u32,
    style: u32,
    (x, y, width, height): (i32, i32, i32, i32),
    icon: usize,
) -> HWND {
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    const CLASS: PCWSTR = w!("WinMac.title");
    let title: Vec<_> = winmac_gpu::window_title().encode_utf16().chain([0]).collect();
    // SAFETY: registers our class (again is harmless) and creates a window
    // of it.
    unsafe {
        let instance = GetModuleHandleW(std::ptr::null());
        let class = wm::WNDCLASSEXW {
            cbSize: size_of::<wm::WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(stand_in_proc),
            hInstance: instance,
            hCursor: wm::LoadCursorW(std::ptr::null_mut(), wm::IDC_ARROW),
            lpszClassName: CLASS,
            ..std::mem::zeroed()
        };
        wm::RegisterClassExW(&class);
        let window = wm::CreateWindowExW(
            ex_style,
            CLASS,
            title.as_ptr(),
            style,
            x,
            y,
            width,
            height,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            instance,
            std::ptr::null(),
        );
        if !window.is_null() && icon != 0 {
            for kind in [wm::ICON_BIG, wm::ICON_SMALL] {
                wm::SendMessageW(window, wm::WM_SETICON, kind as usize, icon as isize);
            }
        }
        window
    }
}

/// Destroys a stand-in (posted when the title's window goes).
const DESTROY_STAND_IN: u32 = wm::WM_APP + 0x7649;

/// The stand-in shown (the process has one), for the display mode.
static STAND_IN_WINDOW: AtomicUsize = AtomicUsize::new(0);

/// `width` x `height` grown by what `to`'s frame takes beyond `from`'s, so
/// the client area stays the size it would have had.
fn grown_for(ex_style: u32, from: u32, to: u32, width: i32, height: i32) -> (i32, i32) {
    if from == to || width <= 0 || height <= 0 {
        return (width, height);
    }
    let frame = |style: u32| {
        let mut rect = RECT::default();
        // SAFETY: `rect` is a live in/out rectangle.
        unsafe { wm::AdjustWindowRectEx(&mut rect, style, 0, ex_style) };
        (rect.right - rect.left, rect.bottom - rect.top)
    };
    let (before, after) = (frame(from), frame(to));
    (width + (after.0 - before.0).max(0), height + (after.1 - before.1).max(0))
}

/// Carries the display mode's steps out (`crate::display_mode`), posted
/// to the stand-in so they run on its thread.
const APPLY_DISPLAY: u32 = wm::WM_APP + 0x764A;
/// The stand-in's timer for the display mode's next look.
const DISPLAY_TIMER: usize = 0x764A;

/// Wakes the stand-in's thread for the display mode (never waits).
fn wake_display() {
    let window = STAND_IN_WINDOW.load(Ordering::Acquire) as HWND;
    if !window.is_null() {
        // SAFETY: a post to our window; a destroyed one fails harmlessly.
        unsafe { wm::PostMessageW(window, APPLY_DISPLAY, 0, 0) };
    }
}

/// The windowed placement borderless keeps: style, extended style and the
/// placement (size, position, maximized).
static WINDOWED: Mutex<Option<(isize, isize, wm::WINDOWPLACEMENT)>> = Mutex::new(None);

fn milliseconds() -> u64 {
    static EPOCH: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    EPOCH.get_or_init(std::time::Instant::now).elapsed().as_millis() as u64
}

/// What AppKit says of the window, through the Metal bridge.
fn display_host() -> display_mode::Host {
    match winmac_gpu::metal_display(None, None) {
        // No Metal backend (D3DMetal): nothing will answer.
        None if !winmac_gpu::metal_on() => display_mode::Host { known: true, ..Default::default() },
        None => display_mode::Host::default(),
        Some(d) => display_mode::Host { known: d.seen, native: d.native, busy: d.busy, capable: d.capable },
    }
}

/// The display mode's steps until one has to wait; on the stand-in's
/// thread.
fn run_display(hwnd: HWND) {
    // SAFETY: our window, on its thread.
    unsafe { wm::KillTimer(hwnd, DISPLAY_TIMER) };
    if display_target::enabled() && !WATCHING.swap(true, Ordering::AcqRel) {
        // SAFETY: our window, on its thread.
        unsafe { wm::SetTimer(hwnd, DISPLAY_WATCH_TIMER, display_target::WATCH_MS, None) };
        tracing::info!("display: following the preferred display ({})", display_target::preference().token());
    }
    for _ in 0..4 {
        let host = display_host();
        let (step, change) = display_mode::with(|c| (c.next(host, milliseconds()), c.take_change()));
        if let Some(mode) = change {
            tracing::info!("display: now {}", mode.name());
            crate::settings::display_mode_changed(mode);
        }
        let wait = match step {
            display_mode::Step::Idle => return,
            display_mode::Step::Borderless => {
                enter_borderless(hwnd);
                continue;
            }
            display_mode::Step::Windowed => {
                restore_windowed(hwnd);
                continue;
            }
            display_mode::Step::Relocate => {
                relocate(hwnd);
                continue;
            }
            display_mode::Step::Native(enter) => {
                tracing::info!("display: asking macOS to {} full screen", if enter { "enter" } else { "leave" });
                winmac_gpu::metal_display(Some(enter), None);
                display_mode::POLL_MS
            }
            display_mode::Step::Wait(ms) => ms,
        };
        // SAFETY: our window, on its thread.
        unsafe { wm::SetTimer(hwnd, DISPLAY_TIMER, wait, None) };
        return;
    }
    // SAFETY: our window, on its thread.
    unsafe { wm::SetTimer(hwnd, DISPLAY_TIMER, display_mode::POLL_MS, None) };
}

/// The whole monitor `hwnd` is on (the menu bar's strip included).
fn monitor_of(hwnd: HWND) -> Option<RECT> {
    use windows_sys::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow,
    };
    // SAFETY: plain queries; the output struct is live.
    unsafe {
        let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if monitor.is_null() {
            return None;
        }
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        (GetMonitorInfoW(monitor, &mut info) != 0).then_some(info.rcMonitor)
    }
}

/// Covers the monitor with the window, keeping the windowed placement;
/// winemac.drv then treats it as fullscreen.
fn enter_borderless(hwnd: HWND) {
    // SAFETY: our window, on its thread; the structs are live.
    unsafe {
        let style = wm::GetWindowLongPtrW(hwnd, wm::GWL_STYLE);
        let ex_style = wm::GetWindowLongPtrW(hwnd, wm::GWL_EXSTYLE);
        {
            let mut saved = WINDOWED.lock().unwrap_or_else(|e| e.into_inner());
            if saved.is_none() {
                let mut placement: wm::WINDOWPLACEMENT = std::mem::zeroed();
                placement.length = size_of::<wm::WINDOWPLACEMENT>() as u32;
                if wm::GetWindowPlacement(hwnd, &mut placement) != 0 {
                    *saved = Some((style, ex_style, placement));
                }
            }
        }
        cover(hwnd, style as u32, ex_style as u32);
    }
    winmac_gpu::metal_display(None, Some(true));
}

/// The borderless window on its monitor's whole area (again after a
/// display change).
fn cover(hwnd: HWND, style: u32, ex_style: u32) {
    let followed = preferred_display();
    let area = match &followed {
        Some((target, whole, work)) => {
            display_target::with_follower(|f| f.settle(target));
            *COVERED.lock().unwrap_or_else(|e| e.into_inner()) = Some(*work);
            tracing::info!(display = %target.describe(), "display: borderless on the preferred display");
            Some(*whole)
        }
        None => monitor_of(hwnd),
    };
    let Some(area) = area else {
        tracing::warn!("display: no monitor for the window; it stays as it is");
        return;
    };
    // SAFETY: our window, on its thread.
    unsafe {
        wm::SetWindowLongPtrW(hwnd, wm::GWL_STYLE, display_mode::borderless_style(style) as isize);
        wm::SetWindowLongPtrW(hwnd, wm::GWL_EXSTYLE, display_mode::borderless_ex_style(ex_style) as isize);
        wm::SetWindowPos(
            hwnd,
            wm::HWND_TOP,
            area.left,
            area.top,
            area.right - area.left,
            area.bottom - area.top,
            wm::SWP_FRAMECHANGED | wm::SWP_NOOWNERZORDER,
        );
    }
    tracing::info!(left = area.left, top = area.top, right = area.right, bottom = area.bottom, "display: borderless over the monitor");
}

/// Puts the windowed style and placement back.
fn restore_windowed(hwnd: HWND) {
    let saved = WINDOWED.lock().unwrap_or_else(|e| e.into_inner()).take();
    winmac_gpu::metal_display(None, Some(false));
    let Some((style, ex_style, placement)) = saved else {
        tracing::warn!("display: no windowed placement kept; the window stays as it is");
        return;
    };
    // SAFETY: our window, on its thread; the placement is the one it had.
    unsafe {
        wm::SetWindowLongPtrW(hwnd, wm::GWL_STYLE, style);
        wm::SetWindowLongPtrW(hwnd, wm::GWL_EXSTYLE, ex_style);
        wm::SetWindowPlacement(hwnd, &placement);
        wm::SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            0,
            0,
            0,
            0,
            wm::SWP_FRAMECHANGED | wm::SWP_NOMOVE | wm::SWP_NOSIZE | wm::SWP_NOZORDER | wm::SWP_NOOWNERZORDER,
        );
    }
    // Borderless followed the displays (an unplugged display, a new preference): the window comes back on the
    // display it covered, not where it was before.
    if let Some(work) = COVERED.lock().unwrap_or_else(|e| e.into_inner()).take()
        && !on_area(hwnd, &work)
    {
        move_into(hwnd, &work);
    }
    tracing::info!("display: windowed again");
}

/// The display borderless covered last (its work area), for the way back to windowed.
static COVERED: Mutex<Option<RECT>> = Mutex::new(None);
/// The display the follower chose ([`watch_displays`]) for the next [`display_mode::Step::Relocate`].
static RELOCATE_TO: Mutex<Option<display_target::Screen>> = Mutex::new(None);
/// The display watch's timer runs.
static WATCHING: AtomicBool = AtomicBool::new(false);
/// A change is settling, or Wine said the displays changed: look again at the next tick.
static UNSETTLED: AtomicBool = AtomicBool::new(false);
/// The stand-in's timer for the display watch.
const DISPLAY_WATCH_TIMER: usize = 0x764B;

/// Whether the window's centre is in `area`.
fn on_area(hwnd: HWND, area: &RECT) -> bool {
    let mut r = RECT::default();
    // SAFETY: our window; `r` is live.
    if unsafe { wm::GetWindowRect(hwnd, &mut r) } == 0 {
        return false;
    }
    let (x, y) = ((r.left + r.right) / 2, (r.top + r.bottom) / 2);
    x >= area.left && x < area.right && y >= area.top && y < area.bottom
}

/// The window, at its size (shrunk to fit), centred in `area`.
fn move_into(hwnd: HWND, area: &RECT) {
    let mut r = RECT::default();
    // SAFETY: our window; `r` is live.
    if unsafe { wm::GetWindowRect(hwnd, &mut r) } == 0 {
        return;
    }
    let (w, h) = fit_into(area, r.right - r.left, r.bottom - r.top);
    let (x, y) = (area.left + (area.right - area.left - w) / 2, area.top + (area.bottom - area.top - h) / 2);
    // SAFETY: our window, on its thread.
    unsafe {
        wm::SetWindowPos(hwnd, std::ptr::null_mut(), x, y, w, h, wm::SWP_NOZORDER | wm::SWP_NOOWNERZORDER | wm::SWP_NOACTIVATE)
    };
    tracing::info!(x, y, width = w, height = h, "display: window moved to another display");
}

/// [`display_mode::Step::Relocate`]: the window onto the display chosen, in the mode it is in.
fn relocate(hwnd: HWND) {
    let chosen = RELOCATE_TO.lock().unwrap_or_else(|e| e.into_inner()).take();
    match display_mode::current() {
        display_mode::Mode::Borderless => {
            // SAFETY: our window, on its thread.
            let (style, ex_style) = unsafe {
                (wm::GetWindowLongPtrW(hwnd, wm::GWL_STYLE), wm::GetWindowLongPtrW(hwnd, wm::GWL_EXSTYLE))
            };
            cover(hwnd, style as u32, ex_style as u32);
        }
        _ => {
            let Some((target, _, work)) = preferred_display() else { return };
            if let Some(c) = &chosen
                && c.id != target.id
            {
                tracing::info!(chosen = %c.name, now = %target.name, "display: the displays changed again; going by the latest");
            }
            display_target::with_follower(|f| f.settle(&target));
            if !on_area(hwnd, &work) {
                move_into(hwnd, &work);
            }
        }
    }
}

/// The display watch (`WINMAC_DISPLAY_FOLLOW=1`), twice a second on the stand-in's thread: one cheap call for the
/// bridge's count of display changes; the displays are listed only after a change, a new preference or while a
/// change settles. A move goes through the display mode's steps ([`display_mode::Step::Relocate`]).
fn watch_displays(hwnd: HWND) {
    static LAST_EPOCH: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(u64::MAX);
    let epoch = winmac_gpu::metal_display_epoch();
    let changed = epoch.is_some_and(|e| LAST_EPOCH.swap(e, Ordering::AcqRel) != e);
    let pending = display_target::take_pending();
    if !(changed || pending || UNSETTLED.load(Ordering::Acquire)) {
        return;
    }
    let Some(screens) = crate::settings::screens_now() else {
        return;
    };
    let preference = display_target::preference();
    let was = display_target::with_follower(|f| f.placed_id().map(str::to_owned));
    let step = display_target::with_follower(|f| f.look(&preference, &screens, milliseconds()));
    match step {
        display_target::Move::Stay => UNSETTLED.store(false, Ordering::Release),
        display_target::Move::Wait(_) => UNSETTLED.store(true, Ordering::Release),
        display_target::Move::To(target) => {
            UNSETTLED.store(false, Ordering::Release);
            match was.as_deref() {
                Some(id) if id != target.id && !screens.iter().any(|s| s.id == id) => {
                    tracing::warn!(to = %target.describe(), "display: the game's display was disconnected; moving the game")
                }
                Some(id) if id != target.id => {
                    tracing::info!(to = %target.describe(), "display: moving the game to its preferred display")
                }
                _ => tracing::info!(to = %target.describe(), "display: the game's display changed; fitting the game to it"),
            }
            *RELOCATE_TO.lock().unwrap_or_else(|e| e.into_inner()) = Some(target);
            display_mode::with(display_mode::Controller::relocate);
            run_display(hwnd);
        }
    }
}

extern "system" fn stand_in_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        // A user close (close button, Alt+F4, window or taskbar menu).
        wm::WM_CLOSE => {
            end_title("window closed", Box::new(|| {}));
            return 0;
        }
        // No window menu from the keyboard (see `window_proc`): here it
        // would stop only this thread, but it takes keys the title wants.
        wm::WM_SYSCOMMAND if wparam & 0xFFF0 == wm::SC_KEYMENU as usize => return 0,
        DESTROY_STAND_IN => {
            let _ = STAND_IN_WINDOW.compare_exchange(hwnd as usize, 0, Ordering::AcqRel, Ordering::Relaxed);
            // SAFETY: our window, on its thread.
            unsafe { wm::DestroyWindow(hwnd) };
            return 0;
        }
        APPLY_DISPLAY => {
            run_display(hwnd);
            return 0;
        }
        wm::WM_TIMER if wparam == DISPLAY_TIMER => {
            run_display(hwnd);
            return 0;
        }
        wm::WM_TIMER if wparam == DISPLAY_WATCH_TIMER => {
            watch_displays(hwnd);
            return 0;
        }
        // Following the preferred display: the watch looks at the displays once they settle.
        wm::WM_DISPLAYCHANGE if display_target::enabled() => UNSETTLED.store(true, Ordering::Release),
        // A display came or went: borderless covers its monitor again.
        wm::WM_DISPLAYCHANGE if display_mode::current() == display_mode::Mode::Borderless => {
            // SAFETY: our window, on its thread.
            let (style, ex_style) = unsafe {
                (wm::GetWindowLongPtrW(hwnd, wm::GWL_STYLE), wm::GetWindowLongPtrW(hwnd, wm::GWL_EXSTYLE))
            };
            cover(hwnd, style as u32, ex_style as u32);
        }
        // SAFETY: ends `pump`, the loop of this window's thread.
        wm::WM_DESTROY => unsafe { wm::PostQuitMessage(0) },
        _ => {}
    }
    // SAFETY: the default handling for our window.
    unsafe { wm::DefWindowProcW(hwnd, message, wparam, lparam) }
}

/// The message loop of a stand-in's thread, until its window is destroyed.
fn pump() {
    // SAFETY: the standard message loop of this thread's window.
    unsafe {
        let mut message: wm::MSG = std::mem::zeroed();
        while wm::GetMessageW(&mut message, std::ptr::null_mut(), 0, 0) > 0 {
            wm::TranslateMessage(&message);
            wm::DispatchMessageW(&message);
        }
    }
}

/// The stand-in shown for `hwnd`, or null.
fn stand_in_of(hwnd: HWND) -> HWND {
    // SAFETY: a plain query; another window gives null.
    unsafe { wm::GetPropW(hwnd, STAND_IN) }
}

/// A title shows its window: shows the stand-in instead. Returns whether it
/// was visible before, as `ShowWindow` does.
pub extern "system" fn ShowWindow(hwnd: HWND, command: i32) -> i32 {
    let window = stand_in_of(hwnd);
    let target = if window.is_null() { hwnd } else { window };
    // SAFETY: the title's window, or our stand-in for it, whose thread
    // always reads its messages, so this never waits long.
    let was = unsafe { wm::ShowWindow(target, command) };
    // Shown: the display mode asked for (settings, `WINMAC_DISPLAY_MODE`)
    // applies from now on.
    static SHOWN: AtomicBool = AtomicBool::new(false);
    if !window.is_null() && command != wm::SW_HIDE && !SHOWN.swap(true, Ordering::AcqRel) {
        display_mode::set_wake(wake_display);
    }
    was
}

/// Puts our procedure in front of the title's.
fn hook(hwnd: HWND) {
    if hwnd.is_null() {
        return;
    }
    // SAFETY: a window this thread just created. The title's procedure is
    // stored before ours can run.
    unsafe {
        let title = wm::GetWindowLongPtrW(hwnd, wm::GWLP_WNDPROC);
        wm::SetPropW(hwnd, TITLE_PROC, title as *mut c_void);
        wm::SetWindowLongPtrW(hwnd, wm::GWLP_WNDPROC, window_proc as *const () as isize);
    }
}

extern "system" fn window_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    // A user close (close button, Alt+F4, window or taskbar menu); a
    // console title never sees one, nor a WM_CLOSE from it.
    if message == wm::WM_SYSCOMMAND && wparam & 0xFFF0 == wm::SC_CLOSE as usize {
        end_title("window closed", Box::new(|| {}));
        return 0;
    }
    // Alt or F10 puts a window into menu mode: the system runs a modal menu
    // loop on the thread that owns the window, which is the title's. The
    // title then stops (no frames, no input) until a key ends the loop, and
    // nothing shows it, since the window has no menu bar; the title
    // aborts itself about half a minute later. A console has no window
    // menu. The mouse still opens it from the title bar.
    if message == wm::WM_SYSCOMMAND && wparam & 0xFFF0 == wm::SC_KEYMENU as usize {
        return 0;
    }
    // SAFETY: the procedure `hook` stored, called the way the system would.
    unsafe {
        let title = wm::GetPropW(hwnd, TITLE_PROC);
        let window = stand_in_of(hwnd);
        if message == wm::WM_NCDESTROY {
            wm::RemovePropW(hwnd, TITLE_PROC);
            if !window.is_null() {
                wm::RemovePropW(hwnd, STAND_IN);
                wm::PostMessageW(window, DESTROY_STAND_IN, 0, 0);
            }
        }
        let title = std::mem::transmute::<*mut c_void, wm::WNDPROC>(title);
        wm::CallWindowProcW(title, hwnd, message, wparam, lparam)
    }
}

/// Suspends the title as the console does when it ends it, runs `then`
/// (once), then ends the process. Returns at once; later calls do nothing.
pub(crate) fn end_title(why: &'static str, then: Box<dyn FnOnce() + Send>) {
    static ENDING: AtomicBool = AtomicBool::new(false);
    if ENDING.swap(true, Ordering::SeqCst) {
        return;
    }
    super::gameinput::stop_dualsense();
    let constrain = constrained().clone();
    let suspend = routines().clone();
    tracing::info!(
        constrained = constrain.len(),
        routines = suspend.len(),
        "{why}: suspending the title"
    );
    // Whoever comes first (the routines or the deadline) runs `then`; the
    // other waits for it, so the process never ends halfway through.
    let then = std::sync::Arc::new(Mutex::new(Some(then)));
    let finish = move |how: &str| {
        let mut then = then.lock().unwrap_or_else(|e| e.into_inner());
        tracing::info!("{how}; ending the title");
        if let Some(then) = then.take() {
            then();
        }
        end();
    };
    let late = finish.clone();
    // Not on the calling thread: titles hand the suspend to their window
    // thread and wait for it inside the routine.
    std::thread::spawn(move || {
        constrain_then_suspend(&constrain, &suspend);
        finish("title suspended");
    });
    std::thread::spawn(move || {
        std::thread::sleep(SUSPEND_DEADLINE);
        late("title did not finish suspending in time");
    });
}

/// Runs the constrained-change routines (constrained), then the suspend
/// routines (quiesced), as the console does when it suspends a title.
/// The title's suspend routine waits for a state that only its
/// constrained routine brings about; called alone it never returns.
fn constrain_then_suspend(constrain: &[Registration], suspend: &[Registration]) {
    for &(_, routine, context) in constrain.iter().chain(suspend) {
        routine(1, context as *mut c_void);
    }
}

/// Set in the environment of a relaunched `winmac`: an inherited handle
/// of the process it replaces.
const RELAUNCHED_FROM: &str = "WINMAC_RELAUNCHED_FROM";

/// Starts `winmac` again with `args` (after the title has suspended); the
/// new process waits until this one has ended.
pub(crate) fn relaunch(args: Vec<std::ffi::OsString>) {
    use windows_sys::Win32::Foundation::{DUPLICATE_SAME_ACCESS, DuplicateHandle, HANDLE};
    let mut me: HANDLE = std::ptr::null_mut();
    // SAFETY: an inheritable duplicate of our own process handle.
    let duplicated = unsafe {
        DuplicateHandle(
            GetCurrentProcess(),
            GetCurrentProcess(),
            GetCurrentProcess(),
            &mut me,
            0,
            1,
            DUPLICATE_SAME_ACCESS,
        )
    } != 0;
    let spawned = std::env::current_exe().and_then(|exe| {
        let mut command = std::process::Command::new(exe);
        command.args(&args);
        if duplicated {
            command.env(RELAUNCHED_FROM, (me as usize).to_string());
        }
        command.spawn()
    });
    match spawned {
        Ok(child) => tracing::info!(pid = child.id(), ?args, "relaunched"),
        Err(e) => tracing::warn!(%e, "relaunch failed; the title just ends"),
    }
}

/// In a relaunched `winmac`: waits (30 s at most) for the process it
/// replaces to be gone, so the two never share the title's files.
pub fn wait_for_previous() {
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Threading::WaitForSingleObject;
    let Some(handle) = std::env::var(RELAUNCHED_FROM)
        .ok()
        .and_then(|h| h.parse::<usize>().ok())
    else {
        return;
    };
    // SAFETY: removing our own variable before any other thread reads it.
    unsafe { std::env::remove_var(RELAUNCHED_FROM) };
    let handle = handle as HANDLE;
    // SAFETY: the inherited process handle the previous process gave us.
    unsafe {
        WaitForSingleObject(handle, 30_000);
        CloseHandle(handle);
    }
}

fn end() {
    // Compiled host pipelines kept for the next run.
    #[cfg(windows)]
    winmac_gpu::pipeline::save_pipeline_cache();
    // SAFETY: ends this process, as the console ends a suspended title.
    unsafe { TerminateProcess(GetCurrentProcess(), 0) };
}

pub(crate) fn module() -> HleModule {
    HleModule {
        name: "lifecycle",
        dlls: &[
            "api-ms-win-core-psm-appnotify-*",
            "ext-ms-win-rtcore-ntuser-window-*",
        ],
        exports: vec![
            hle_export!(RegisterAppStateChangeNotification),
            hle_export!(UnregisterAppStateChangeNotification),
            hle_export!(RegisterAppConstrainedChangeNotification),
            hle_export!(UnregisterAppConstrainedChangeNotification),
            hle_export!(CreateWindowExW),
            hle_export!(CreateWindowExA),
            hle_export!(ShowWindow),
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "system" fn noop(_: u8, _: *mut c_void) {}

    #[test]
    #[ignore = "requires exactly two extended displays under Wine"]
    fn secondary_monitor_has_a_distinct_work_area() {
        let secondary = secondary_work_area().expect("exactly one secondary monitor");
        let mut primary = RECT::default();
        // SAFETY: primary is a valid output rectangle.
        let queried = unsafe {
            wm::SystemParametersInfoW(wm::SPI_GETWORKAREA, 0, (&raw mut primary).cast(), 0)
        };
        assert_ne!(queried, 0);
        assert!(
            secondary.right <= primary.left
                || secondary.left >= primary.right
                || secondary.bottom <= primary.top
                || secondary.top >= primary.bottom
        );
        println!(
            "secondary work area: {},{} to {},{}",
            secondary.left, secondary.top, secondary.right, secondary.bottom
        );
    }

    #[test]
    fn registrations_come_and_go() {
        let (mut a, mut b) = (0, 0);
        assert_eq!(
            RegisterAppStateChangeNotification(Some(noop), std::ptr::null_mut(), &mut a),
            0
        );
        assert_eq!(
            RegisterAppStateChangeNotification(Some(noop), std::ptr::null_mut(), &mut b),
            0
        );
        UnregisterAppStateChangeNotification(a);
        let left: Vec<_> = routines().iter().map(|r| r.0).collect();
        assert_eq!(left, [b]);
    }

    #[test]
    fn constrained_registrations_come_and_go() {
        let (mut a, mut b) = (0, 0);
        assert_eq!(
            RegisterAppConstrainedChangeNotification(Some(noop), std::ptr::null_mut(), &mut a),
            0
        );
        assert_eq!(
            RegisterAppConstrainedChangeNotification(Some(noop), std::ptr::null_mut(), &mut b),
            0
        );
        assert_eq!(
            RegisterAppConstrainedChangeNotification(None, std::ptr::null_mut(), &mut a),
            ERROR_INVALID_PARAMETER
        );
        UnregisterAppConstrainedChangeNotification(a);
        let left: Vec<_> = constrained().iter().map(|r| r.0).collect();
        assert_eq!(left, [b]);
    }

    /// What `recording_routine` saw: (context, flag) per call, in order.
    static CALLS: Mutex<Vec<(usize, u8)>> = Mutex::new(Vec::new());

    extern "system" fn recording_routine(flag: u8, context: *mut c_void) {
        CALLS.lock().unwrap().push((context as usize, flag));
    }

    #[test]
    fn constrained_routines_run_before_suspend_routines() {
        let r: Routine = recording_routine;
        constrain_then_suspend(&[(1, r, 10), (2, r, 11)], &[(3, r, 20), (4, r, 21)]);
        assert_eq!(*CALLS.lock().unwrap(), [(10, 1), (11, 1), (20, 1), (21, 1)]);
    }

    #[test]
    fn oversized_windows_shrink_to_the_screen() {
        let area = RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1040,
        };
        assert_eq!(fit_into(&area, 3840, 2160), (1848, 1040));
        assert_eq!(fit_into(&area, 1280, 720), (1280, 720));
        assert_eq!(
            fit_into(&area, wm::CW_USEDEFAULT, 0),
            (wm::CW_USEDEFAULT, 0)
        );
    }

    #[test]
    fn configured_window_limit_fits_4k_into_1080p() {
        let area = RECT {
            left: 100,
            top: 50,
            right: 2660,
            bottom: 1490,
        };
        assert_eq!(
            fit_with_limit(&area, 3840, 2160, Some((1920, 1080))),
            (1920, 1080)
        );
        assert_eq!(
            fit_with_limit(&area, 640, 480, Some((1920, 1080))),
            (640, 480)
        );
        assert_eq!(fit_with_limit(&area, 3840, 2160, None), (2560, 1440));
    }

    #[test]
    fn configured_window_limit_still_respects_the_work_area() {
        let area = RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1040,
        };
        assert_eq!(
            fit_with_limit(&area, 3840, 2160, Some((2560, 1440))),
            (1848, 1040)
        );
        assert_eq!(
            fit_with_limit(&area, wm::CW_USEDEFAULT, 0, Some((1920, 1080))),
            (wm::CW_USEDEFAULT, 0)
        );
    }

    #[test]
    fn configured_window_limit_preserves_non_widescreen_proportions() {
        let area = RECT {
            left: 0,
            top: 0,
            right: 2560,
            bottom: 1440,
        };
        assert_eq!(
            fit_with_limit(&area, 1600, 1200, Some((1920, 1080))),
            (1440, 1080)
        );
    }

    #[test]
    fn window_limit_requires_two_positive_dimensions() {
        assert_eq!(parse_window_limit("1920x1080"), Some((1920, 1080)));
        assert_eq!(parse_window_limit(" 1920 X 1080 "), Some((1920, 1080)));
        for bad in [
            "",
            "1920",
            "0x1080",
            "1920x0",
            "-1x1080",
            "1920x-1",
            "1920x1080x2",
            "2147483648x1080",
        ] {
            assert_eq!(parse_window_limit(bad), None, "{bad}");
        }
    }

    #[test]
    fn hooked_windows_still_reach_the_title_procedure() {
        let null = std::ptr::null_mut();
        let hwnd = CreateWindowExW(
            0,
            w!("STATIC"),
            w!("before"),
            0,
            0,
            0,
            10,
            10,
            null,
            null,
            null,
            std::ptr::null(),
        );
        assert!(!hwnd.is_null());
        let mut text = [0u16; 16];
        // SAFETY: our window; the buffer holds 16 characters.
        unsafe {
            wm::SetWindowTextW(hwnd, w!("after"));
            let n = wm::GetWindowTextW(hwnd, text.as_mut_ptr(), 16);
            assert_eq!(String::from_utf16_lossy(&text[..n as usize]), "after");
            assert!(!wm::GetPropW(hwnd, TITLE_PROC).is_null());
            wm::DestroyWindow(hwnd);
        }
    }

    /// Whether `hwnd`'s thread answers a message within `ms`.
    fn answers(hwnd: HWND, ms: u32) -> bool {
        let mut result = 0;
        // SAFETY: a plain message with a timeout.
        unsafe {
            wm::SendMessageTimeoutW(hwnd, wm::WM_NULL, 0, 0, wm::SMTO_NORMAL, ms, &mut result) != 0
        }
    }

    fn thread_of(hwnd: HWND) -> u32 {
        // SAFETY: a plain query.
        unsafe { wm::GetWindowThreadProcessId(hwnd, std::ptr::null_mut()) }
    }

    #[test]
    fn a_title_window_is_shown_through_a_stand_in_that_always_answers() {
        // A "title thread" makes its window and then stops reading messages
        // for a while, as a title does in a slow frame or a load.
        let (made, window) = std::sync::mpsc::channel();
        let (done, finish) = std::sync::mpsc::channel::<()>();
        let title = std::thread::spawn(move || {
            let null = std::ptr::null_mut();
            let hwnd = CreateWindowExW(
                0,
                w!("STATIC"),
                w!("stand-in"),
                0,
                0,
                0,
                10,
                10,
                null,
                null,
                null,
                std::ptr::null(),
            );
            made.send(hwnd as usize).unwrap();
            let _ = finish.recv();
            // SAFETY: this thread's window.
            unsafe { wm::DestroyWindow(hwnd) };
        });
        let hwnd = window.recv().unwrap() as HWND;
        assert!(!hwnd.is_null());
        let stand_in = stand_in_of(hwnd);
        assert!(!stand_in.is_null());
        // SAFETY: plain queries of the two windows.
        unsafe {
            // The title's window is message-only: it can never be shown.
            assert_ne!(wm::GetAncestor(hwnd, wm::GA_PARENT), wm::GetDesktopWindow());
            assert_eq!(
                wm::GetAncestor(stand_in, wm::GA_PARENT),
                wm::GetDesktopWindow()
            );
            assert_eq!(wm::IsWindowVisible(hwnd), 0);
            let mut text = vec![0u16; winmac_gpu::window_title().len() + 2];
            let n = wm::GetWindowTextW(stand_in, text.as_mut_ptr(), text.len() as i32);
            assert_eq!(String::from_utf16_lossy(&text[..n as usize]), winmac_gpu::window_title());
        }
        assert_ne!(thread_of(stand_in), thread_of(hwnd));
        assert!(!answers(hwnd, 200), "The title's thread is not reading");
        assert!(answers(stand_in, 1000), "the stand-in's thread always is");
        done.send(()).unwrap();
        title.join().unwrap();
        // The stand-in goes with the title's window.
        let gone = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(10));
            // SAFETY: a plain query; a destroyed handle gives false.
            unsafe { wm::IsWindow(stand_in) == 0 }
        });
        assert!(gone);
    }

    #[test]
    fn showing_a_title_window_shows_its_stand_in() {
        let null = std::ptr::null_mut();
        let hwnd = CreateWindowExW(
            0,
            w!("STATIC"),
            w!("show"),
            wm::WS_OVERLAPPEDWINDOW,
            0,
            0,
            10,
            10,
            null,
            null,
            null,
            std::ptr::null(),
        );
        let stand_in = stand_in_of(hwnd);
        assert!(!stand_in.is_null());
        // SAFETY: our windows. Minimised and not activated, so the test
        // takes no focus from anything.
        unsafe {
            assert_eq!(ShowWindow(hwnd, wm::SW_SHOWMINNOACTIVE), 0);
            assert_ne!(wm::IsWindowVisible(stand_in), 0);
            assert_ne!(wm::IsIconic(stand_in), 0);
            assert_eq!(wm::IsWindowVisible(hwnd), 0);
            // Renaming the hidden window leaves the visible caption alone.
            wm::SetWindowTextW(hwnd, w!("renamed"));
            let mut text = vec![0u16; winmac_gpu::window_title().len() + 2];
            let n = wm::GetWindowTextW(stand_in, text.as_mut_ptr(), text.len() as i32);
            assert_eq!(String::from_utf16_lossy(&text[..n as usize]), winmac_gpu::window_title());
            wm::DestroyWindow(hwnd);
        }
    }

    thread_local! {
        /// The system commands `recording` received, low four bits cleared.
        static COMMANDS: std::cell::RefCell<Vec<usize>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    /// Stands in for a title's procedure: notes system commands and acts
    /// on none of them (no menu loop, no minimising).
    extern "system" fn recording(
        hwnd: HWND,
        message: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if message == wm::WM_SYSCOMMAND {
            COMMANDS.with(|c| c.borrow_mut().push(wparam & 0xFFF0));
            return 0;
        }
        // SAFETY: the system's default procedure, called as the system would.
        unsafe { wm::DefWindowProcW(hwnd, message, wparam, lparam) }
    }

    #[test]
    fn the_keyboard_menu_never_reaches_the_title() {
        let null = std::ptr::null_mut();
        let hwnd = CreateWindowExW(
            0,
            w!("STATIC"),
            w!("menu"),
            0,
            0,
            0,
            10,
            10,
            null,
            null,
            null,
            std::ptr::null(),
        );
        assert!(!hwnd.is_null());
        // SAFETY: our window, owned by this thread, so each message is
        // handled before SendMessageW returns. `recording` stands in for the
        // title's procedure and the original is put back before the window
        // is destroyed.
        unsafe {
            let title = wm::GetPropW(hwnd, TITLE_PROC);
            wm::SetPropW(hwnd, TITLE_PROC, recording as *const () as *mut c_void);
            let command = |c: u32, key: u8| {
                wm::SendMessageW(hwnd, wm::WM_SYSCOMMAND, c as usize, LPARAM::from(key))
            };
            command(wm::SC_KEYMENU, 0); // Alt or F10
            command(wm::SC_KEYMENU, b' '); // Alt+Space
            command(wm::SC_KEYMENU | 1, 0); // the low bits are the system's
            command(wm::SC_MINIMIZE, 0);
            wm::SetPropW(hwnd, TITLE_PROC, title);
            wm::DestroyWindow(hwnd);
        }
        let seen = COMMANDS.with(|c| c.borrow().clone());
        assert_eq!(seen, [wm::SC_MINIMIZE as usize]);
    }
}
