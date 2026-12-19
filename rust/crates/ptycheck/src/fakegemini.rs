//! `tally-fakegemini`: one binary that plays two inert processes of the Gemini send checks (gemini_send.rs).
//!
//! Copied to a path whose last component is `herdr` it is the fake herdr TUI: it starts the second
//! copy on a pseudo terminal and idles. Copied to `.../bin/gemini` it is the fake Gemini: it idles.
//! The census (agent-census) finds the second by the path of its executable, the terminal it sits on
//! and the `herdr` process above it, exactly as it finds a real one; nothing here reads or writes a
//! screen, the fake herdr API server (in `tally-ptycheck`) does that. Neither process ever execs
//! itself or anything else but the one path it was given.
//!
//! `herdr <gemini executable> <script> <cwd> <socket> <info dir>`: writes `<info dir>/pid` and `<info dir>/tty`.

use std::ffi::CString;

pub fn main() {
    let args: Vec<String> = std::env::args().collect();
    let me = std::env::current_exe().ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned())).unwrap_or_default();
    if me == "herdr" && args.len() == 6 {
        herdr(&args[1], &args[2], &args[3], &args[4], &args[5]);
    }
    idle();
}

/// Idles for at most ten minutes: a check that was cut short must not leave a window behind.
fn idle() -> ! {
    for _ in 0..600 {
        std::thread::sleep(std::time::Duration::from_secs(1));
    }
    std::process::exit(0)
}

fn herdr(gemini: &str, script: &str, cwd: &str, socket: &str, info: &str) -> ! {
    let (gemini_c, script_c, cwd_c) = (CString::new(gemini).unwrap(), CString::new(script).unwrap(), CString::new(cwd).unwrap());
    let env = [CString::new(format!("HERDR_SOCKET_PATH={socket}")).unwrap(), CString::new("HERDR_PANE_ID=w1:p1").unwrap(), CString::new("PATH=/usr/bin:/bin").unwrap()];
    let mut env_ptrs: Vec<*const libc::c_char> = env.iter().map(|e| e.as_ptr()).collect();
    env_ptrs.push(std::ptr::null());
    let argv = [gemini_c.as_ptr(), script_c.as_ptr(), std::ptr::null()];
    let (mut master, mut name) = (0, [0 as libc::c_char; 128]);
    let mut size = libc::winsize { ws_row: 47, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0 };
    // SAFETY: forkpty gets valid out-pointers; the child only calls async-signal-safe chdir/execve/_exit.
    let pid = unsafe { libc::forkpty(&mut master, name.as_mut_ptr(), std::ptr::null_mut(), &mut size) };
    assert!(pid >= 0, "forkpty failed");
    if pid == 0 {
        unsafe {
            libc::chdir(cwd_c.as_ptr());
            libc::execve(gemini_c.as_ptr(), argv.as_ptr(), env_ptrs.as_ptr());
            libc::_exit(127);
        }
    }
    // SAFETY: forkpty wrote a NUL-terminated slave name.
    let tty = unsafe { std::ffi::CStr::from_ptr(name.as_ptr()) }.to_string_lossy().into_owned();
    let _ = std::fs::write(format!("{info}/tty"), &tty);
    let _ = std::fs::write(format!("{info}/pid"), pid.to_string());
    // The terminal's output is never read: the fake Gemini prints nothing.
    idle()
}
