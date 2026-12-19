//! The hand-over every `tally` entry binary ends in: replace this process with the Swift CLI
//! beside it. Lives here so an entry built elsewhere (an overlay's own launcher) forwards through
//! the same code as the public one. See crates/cli/src/main.rs for why this is a raw `execv`.
use std::ffi::{c_char, c_int, CString};
use std::io::Write;
use std::os::unix::ffi::OsStrExt;

extern "C" {
    fn execv(path: *const c_char, argv: *const *const c_char) -> c_int;
    fn usleep(microseconds: u32) -> c_int;
}

/// How long a missing Swift CLI is waited for: the moment an installer swaps the bundle.
pub(crate) const MISSING_RETRIES: u32 = 10;
pub(crate) const MISSING_WAIT_US: u32 = 50_000;

pub(crate) fn fail(message: &str) -> c_int {
    let _ = writeln!(std::io::stderr(), "tally: {message}");
    127
}

/// The Swift CLI beside this binary, as the C string both the `execv` and the keeper's spawn take.
pub(crate) fn swift_target() -> Result<CString, c_int> {
    let entry = match std::env::current_exe().and_then(std::fs::canonicalize) {
        Ok(path) => path,
        Err(error) => return Err(fail(&format!("cannot locate this binary: {error}"))),
    };
    let Some(target) = crate::paths::swift_cli(&entry) else {
        return Err(fail("cannot locate the Swift CLI"));
    };
    CString::new(target.as_os_str().as_bytes())
        .map_err(|_| fail("Swift CLI path contains a NUL byte"))
}

/// Execs the Swift CLI with `argv` (the NULL-terminated vector `main` received); returns only on
/// failure, with the exit code to use.
pub fn forward(argv: *const *const c_char) -> c_int {
    if let Some(code) = lifecycle(argv) {
        return code;
    }
    let c_target = match swift_target() {
        Ok(target) => target,
        Err(code) => return code,
    };
    let target = std::path::Path::new(std::ffi::OsStr::from_bytes(c_target.to_bytes()));
    let mut attempt = 0;
    loop {
        // Returns only on failure.
        unsafe { execv(c_target.as_ptr(), argv) };
        let error = std::io::Error::last_os_error();
        if error.kind() == std::io::ErrorKind::NotFound && attempt < MISSING_RETRIES {
            attempt += 1;
            unsafe { usleep(MISSING_WAIT_US) };
            continue;
        }
        return fail(&format!("cannot start {}: {error}", target.display()));
    }
}

/// Route only the lifecycle surface to the ty executable in the same bundle.
/// All other commands keep the original raw hand-over and keeper behavior.
fn lifecycle(argv: *const *const c_char) -> Option<c_int> {
    if argv.is_null() || unsafe { (*argv).is_null() } {
        return None;
    }
    let first = unsafe { *argv.add(1) };
    if first.is_null() {
        return None;
    }
    let word = unsafe { std::ffi::CStr::from_ptr(first) }.to_bytes();
    // The PATH shim execs Codex in its own process. Register that shell, without
    // forwarding its arguments or changing its stdin, before letting it proceed.
    #[cfg(target_os = "macos")]
    if word == b"__codex-shim-start" && unsafe { (*argv.add(2)).is_null() } {
        let parent = unsafe { libc::getppid() };
        let registered = parent > 1 && crate::codex_update::shim_home().is_some_and(|home| {
            crate::codex_update::register_launch(&home.join(".tally"), parent as u32).is_ok()
        });
        return Some(if registered { 0 } else { 75 });
    }
    let is_verb = |v: &[u8]| matches!(v, b"install" | b"doctor" | b"repair" | b"uninstall");
    let selected = if is_verb(word) {
        true
    } else if word == b"help" {
        let second = unsafe { *argv.add(2) };
        !second.is_null()
            && is_verb(unsafe { std::ffi::CStr::from_ptr(second) }.to_bytes())
            && unsafe { (*argv.add(3)).is_null() }
    } else {
        false
    };
    if !selected {
        return None;
    }
    let entry = match std::env::current_exe().and_then(std::fs::canonicalize) {
        Ok(p) => p,
        Err(e) => return Some(fail(&format!("cannot locate this binary: {e}"))),
    };
    let Some(parent) = entry.parent() else {
        return Some(fail("cannot locate ty"));
    };
    let target = parent.join("ty");
    if std::fs::canonicalize(&target).is_ok_and(|path| path == entry) {
        return Some(fail("cannot start ty: recursive shortcut"));
    }
    let c_target = match CString::new(target.as_os_str().as_bytes()) {
        Ok(p) => p,
        Err(_) => return Some(fail("ty path contains a NUL byte")),
    };
    unsafe { execv(c_target.as_ptr(), argv) };
    Some(fail(&format!(
        "cannot start {}: {}",
        target.display(),
        std::io::Error::last_os_error()
    )))
}
