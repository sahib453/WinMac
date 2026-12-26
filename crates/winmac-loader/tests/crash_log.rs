#![cfg(windows)]

use std::path::PathBuf;
use std::process::Command;

use windows_sys::Win32::Foundation::EXCEPTION_BREAKPOINT;
use windows_sys::Win32::System::Diagnostics::Debug::{
    AddVectoredExceptionHandler, EXCEPTION_CONTINUE_EXECUTION, EXCEPTION_CONTINUE_SEARCH,
    EXCEPTION_POINTERS, RaiseException,
};

const TEST_LOG: &str = "WINMAC_TEST_CRASH_LOG";

#[test]
fn first_chance_breakpoint_logging() {
    if let Some(log) = std::env::var_os(TEST_LOG) {
        winmac_loader::log_crashes_to(PathBuf::from(log));
        winmac_loader::note_title_output("synthetic title output");
        winmac_loader::report_crashes();

        unsafe extern "system" fn handle_breakpoint(info: *mut EXCEPTION_POINTERS) -> i32 {
            // SAFETY: the system passes valid exception pointers.
            if unsafe { (*(*info).ExceptionRecord).ExceptionCode } == EXCEPTION_BREAKPOINT {
                EXCEPTION_CONTINUE_EXECUTION
            } else {
                EXCEPTION_CONTINUE_SEARCH
            }
        }

        // SAFETY: register after WinMac's vectored handler. This synthetic
        // breakpoint is continuable and the handler needs no extra data.
        unsafe {
            assert!(!AddVectoredExceptionHandler(0, Some(handle_breakpoint)).is_null());
            RaiseException(EXCEPTION_BREAKPOINT as u32, 0, 0, std::ptr::null());
        }
        return;
    }

    let dir = tempfile::tempdir().unwrap();
    for opt_in in [false, true] {
        let log = dir.path().join(format!("breakpoint-{opt_in}.log"));
        let mut child = Command::new(std::env::current_exe().unwrap());
        child
            .args(["--exact", "first_chance_breakpoint_logging", "--nocapture"])
            .env(TEST_LOG, &log)
            .env_remove("WINMAC_CRASH_BREAKPOINTS");
        if opt_in {
            child.env("WINMAC_CRASH_BREAKPOINTS", "1");
        }
        let output = child.output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{}\n{stderr}", output.status);
        assert!(stderr.contains("first-chance exception 0x80000003"));

        if cfg!(feature = "diagnostics") && opt_in {
            let report = std::fs::read_to_string(&log).unwrap();
            assert!(report.contains("first-chance exception 0x80000003 at "));
            assert!(report.contains("  #0 "));
            assert!(report.contains("  title said: synthetic title output"));
            assert!(!report.contains("unhandled exception"));
        } else {
            // The log is opened ahead of any crash (so the handler need not allocate);
            // nothing may be written to it.
            assert!(std::fs::metadata(&log).map_or(true, |m| m.len() == 0));
        }
    }
}

/// A thread that faults inside its own print still holds std's `RefCell` around stderr, where a
/// report printed with `eprintln!` panicked ("RefCell already borrowed"). `GetStdHandle` reads the
/// process parameters for each write, so a one-shot guard on a copy of them faults in there.
#[test]
fn a_fault_inside_a_print_is_reported() {
    use std::cell::Cell;
    use std::os::windows::io::AsRawHandle;
    use std::ptr::{null, null_mut};

    use windows_sys::Wdk::System::Threading::{NtQueryInformationProcess, ProcessBasicInformation};
    use windows_sys::Win32::Foundation::{EXCEPTION_GUARD_PAGE, EXCEPTION_INT_DIVIDE_BY_ZERO};
    use windows_sys::Win32::System::Memory::{
        MEM_COMMIT, MEM_RESERVE, PAGE_GUARD, PAGE_READWRITE, VirtualAlloc, VirtualProtect,
    };
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, PROCESS_BASIC_INFORMATION};

    const CHILD: &str = "WINMAC_TEST_FAULT_IN_PRINT";
    thread_local! {
        /// Where the process keeps its stderr handle; set on the printing thread only.
        static SLOT: Cell<usize> = const { Cell::new(0) };
    }

    /// Ahead of WinMac's handler: raises what it reports, still inside the write.
    unsafe extern "system" fn fault(info: *mut EXCEPTION_POINTERS) -> i32 {
        // SAFETY: the system passes valid exception pointers.
        let record = unsafe { &*(*info).ExceptionRecord };
        if record.ExceptionCode != EXCEPTION_GUARD_PAGE || record.ExceptionInformation[1] != SLOT.get() {
            return EXCEPTION_CONTINUE_SEARCH;
        }
        // SAFETY: `go_on` continues it.
        unsafe { RaiseException(EXCEPTION_INT_DIVIDE_BY_ZERO as u32, 0, 0, null()) };
        EXCEPTION_CONTINUE_EXECUTION
    }
    /// Behind it.
    unsafe extern "system" fn go_on(info: *mut EXCEPTION_POINTERS) -> i32 {
        // SAFETY: the system passes valid exception pointers.
        if unsafe { (*(*info).ExceptionRecord).ExceptionCode } == EXCEPTION_INT_DIVIDE_BY_ZERO {
            EXCEPTION_CONTINUE_EXECUTION
        } else {
            EXCEPTION_CONTINUE_SEARCH
        }
    }

    if std::env::var_os(CHILD).is_some() {
        // SAFETY: a query of this process into a structure of its size; the copy has the length the
        // parameters give and lives as long as the process, as do the strings they point to;
        // handlers that need no extra data.
        unsafe {
            let mut process: PROCESS_BASIC_INFORMATION = std::mem::zeroed();
            let (out, size) = ((&raw mut process).cast(), size_of_val(&process) as u32);
            let asked =
                NtQueryInformationProcess(GetCurrentProcess(), ProcessBasicInformation, out, size, null_mut());
            assert_eq!(asked, 0);
            // Into pages of their own, as the original shares its page with other data, and not at
            // their start: that can border this thread's stack, where Wine grows the stack instead.
            let parameters = &raw mut (*process.PebBaseAddress).ProcessParameters;
            let len = *(*parameters).cast::<u32>().add(1) as usize;
            let pages = VirtualAlloc(null(), 0x10000 + len, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
            assert!(!pages.is_null());
            let copy = pages.byte_add(0x10000);
            std::ptr::copy_nonoverlapping((*parameters).cast::<u8>(), copy.cast(), len);
            *parameters = copy.cast();
            let slot = &raw const (**parameters).Reserved2[4];
            assert_eq!(*slot, std::io::stderr().as_raw_handle(), "the slot is not stderr's");
            SLOT.set(slot as usize);

            assert!(!AddVectoredExceptionHandler(1, Some(fault)).is_null());
            winmac_loader::report_crashes();
            assert!(!AddVectoredExceptionHandler(0, Some(go_on)).is_null());
            let mut old = 0;
            assert_ne!(VirtualProtect(slot.cast(), 1, PAGE_READWRITE | PAGE_GUARD, &mut old), 0);
        }
        eprintln!("the interrupted print");
        return;
    }

    let output = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "a_fault_inside_a_print_is_reported", "--nocapture"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{}\n{stderr}", output.status);
    assert!(stderr.contains("first-chance exception 0xc0000094 at "), "{stderr}");
    assert!(stderr.contains("  #0 "), "{stderr}");
    assert!(stderr.contains("the interrupted print"), "{stderr}");
}
