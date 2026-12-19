//! `tally attach` for a herdr Core window: Tally's own framed viewer.
//!
//! `hc attach` cannot be used: it starts a core when none is listening and cannot be told which
//! terminal it must end up on. This viewer talks to the socket itself, and settles WHICH terminal
//! it got before it shows anything:
//!
//!   1. connect, `hello`; the core's id must be the one the window was published for;
//!   2. `terminal.get` on that address (it sets nothing, not even "seen"): `verify_core` (id, address,
//!      live, pid, created_ms, the terminal device). Not the one: nothing was attached or resized;
//!   3. `terminal.attach` on that address, never on a name; the reply names the terminal it attached
//!      and `verify_core` runs again on that SAME connection (the core has no expected-pid field, so a
//!      replacement between 2 and 3 can only be caught here). Not the one: CLOSE, and not a byte
//!      reaches the user's terminal, whose settings were not touched either;
//!   4. only then SIGTERM handling, raw mode, and the stream is shown. Whatever way the viewer ends,
//!      the modes the program turned on in the user's terminal are reset BEFORE its settings return.
//!
//! The viewer never reconnects and never starts anything: a stream that ends ends the viewer.
//! The detach key decoder and `RESET` are ported from herdr-core 0.1.23 `attach.rs` (Apache-2.0).

use crate::frame::{self, Frame};
use crate::herdr_core::{self, Conn, Fail, Terminal, World};
use crate::host;
use serde_json::{json, Value};
use std::os::fd::{AsRawFd, RawFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// ctrl+\ detaches, as in `hc attach`: the control byte, or key code 92 in a kitty or
/// modifyOtherKeys sequence.
const DETACH_BYTE: u8 = 0x1c;
const DETACH_CODE: &str = "92";
/// A key sequence cut off at the end of a read waits this long for its rest (tmux's escape-time);
/// then it was a lone Esc after all.
const ESC_WAIT: Duration = Duration::from_millis(50);

/// What the program may have changed in the user's terminal, undone (hc 0.1.23 `RESET`, checked there
/// against Ghostty's mode list): synchronized output, kitty key flags on both screens, modes back to
/// their defaults, scroll region, cursor, charset, colors. The cursor is saved around the moves home
/// so the next prompt follows the program's last line.
pub const RESET: &[u8] = b"\x1b[?2026l\x1b[?1049h\x1b[=0;1u\x1b[?1049l\x1b[?1047l\x1b[?47l\x1b[=0;1u\x1b[>4;0m\
\x1b7\x1b[4l\x1b[20l\x1b[?1l\x1b[?5l\x1b[?6l\x1b[?66l\x1b[?67l\x1b[?69l\x1b[?9l\x1b[?1000l\x1b[?1001l\x1b[?1002l\
\x1b[?1003l\x1b[?1004l\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1016l\x1b[?2004l\x1b[?2031l\x1b[?2033l\
\x1b[?2048l\x1b[?7h\x1b[?25h\x1b[?1007h\x1b[r\x1b8\x1b[0 q\x1b(B\x1b[0m\
\x1b]104\x1b\\\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\\x1b]22;\x1b\\\r\n";

/// Where the viewer reads keys and shows the screen: the user's terminal, or a test's descriptors.
pub struct Io {
    pub input: RawFd,
    pub output: RawFd,
    /// Follow the terminal's size (SIGWINCH). Off in tests, where a handler would be shared.
    pub watch_resize: bool,
}

pub const TERMINAL: Io = Io { input: 0, output: 1, watch_resize: true };

pub struct Ended {
    pub exit_code: i32,
    /// What to tell the user once their terminal is back to normal; empty for a plain end.
    pub message: String,
}

fn ended(exit_code: i32, message: impl Into<String>) -> Ended {
    Ended { exit_code, message: message.into() }
}

fn stale(why: &str) -> Ended {
    ended(4, format!("stale_target: {why}"))
}

pub fn attach(state_dir: &Path, supervisor_pid: u32, supervisor_start: &str, caller: Option<&str>, io: &Io, world: &World) -> Ended {
    let Some(native) = host::native_read(state_dir, supervisor_pid, supervisor_start).filter(|n| n.core_bound()) else {
        return ended(7, "unsupported_host: this window is not bound to a herdr core terminal");
    };
    let (Some(socket), Some(address)) = (native.socket.as_deref(), native.terminal.as_deref()) else {
        return ended(7, "unsupported_host: the herdr terminal this window runs in was not recorded");
    };
    let (mut conn, hello) = match herdr_core::connect(Path::new(socket), true) {
        Ok(c) => c,
        Err(Fail::Gone(why)) => return stale(&format!("{why}; tally does not start a herdr core")),
        Err(Fail::Unsupported(why)) => return ended(7, format!("unsupported_host: {why}")),
        Err(f) => return ended(1, f.why()),
    };
    if native.core_id.as_deref() != Some(hello.core_id.as_str()) {
        return stale("the herdr core is not the one that held this window");
    }
    // Before anything is attached or resized: is it still the terminal this window was published for?
    let first = match conn.get_raw(address) {
        Ok(r) => r,
        Err(f) => return call_failed(f),
    };
    let Some(first) = Terminal::from_json(&first) else {
        return ended(1, "the herdr core answered terminal.get with something unreadable");
    };
    if let Err(why) = herdr_core::verify_core(&native, &hello.core_id, &first, supervisor_pid, world) {
        return stale(why);
    }
    let (cols, rows) = size(io.output);
    let mut params = json!({"terminal": address, "cols": cols, "rows": rows});
    // A caller equal to the target is how the core spots a self-attach; only a caller that belongs to
    // another core would be a false one.
    if let Some(c) = caller.filter(|c| *c != address || !another_core(Path::new(socket))) {
        params["caller"] = json!(c);
    }
    let reply = match conn.call("terminal.attach", params) {
        Ok(r) => r,
        Err(f) => return call_failed(f),
    };
    let channel = reply["channel"].as_u64().and_then(|c| u32::try_from(c).ok());
    let terminal = Terminal::from_json(&reply["terminal"]);
    let (Some(channel), Some(terminal)) = (channel, terminal) else {
        return ended(1, "the herdr core answered attach with something unreadable");
    };
    if let Err(why) = herdr_core::verify_core(&native, &hello.core_id, &terminal, supervisor_pid, world) {
        let _ = conn.send_frame(channel, frame::CLOSE, b"");
        return stale(why);
    }
    show(conn, channel, io)
}

/// How a failed call ends the viewer: a terminal or core that is gone is a stale target.
fn call_failed(f: Fail) -> Ended {
    match f {
        Fail::Refused { kind, message } if kind == "not_found" || kind == "finished" => {
            stale(&format!("the herdr terminal is gone ({kind}: {message})"))
        }
        Fail::Gone(why) => stale(&why),
        other => ended(1, other.why()),
    }
}

/// True only when this process's own core (`HC_TERMINAL_SOCKET`) is surely not the one at `socket`:
/// a different path AND a different socket file. Anything unreadable counts as the same core.
fn another_core(socket: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let Some(mine) = std::env::var_os("HC_TERMINAL_SOCKET").map(PathBuf::from) else { return false };
    if mine == socket {
        return false;
    }
    match (std::fs::metadata(&mine), std::fs::metadata(socket)) {
        (Ok(a), Ok(b)) => (a.dev(), a.ino()) != (b.dev(), b.ino()),
        _ => false,
    }
}

/// The stream, after the terminal has been proven. Owns the user's terminal until it returns.
fn show(mut conn: Conn, channel: u32, io: &Io) -> Ended {
    let _ = conn.stream.set_read_timeout(None);
    match holding(io, || stream(&mut conn, channel, io)) {
        Ok(end) => end,
        Err(end) => {
            let _ = conn.send_frame(channel, frame::CLOSE, b"");
            end
        }
    }
}

/// Runs `body` with the user's terminal taken over: SIGTERM watched, raw mode, resize followed.
/// However `body` ends (return, panic), the terminal gets `RESET` first, then its settings, then
/// the previous SIGTERM action back. Public only so a test can unwind through the real guard.
#[doc(hidden)]
pub fn holding<R>(io: &Io, body: impl FnOnce() -> R) -> Result<R, Ended> {
    let term = Termination::install().ok_or_else(|| ended(1, "the viewer could not take over SIGTERM"))?;
    let _screen = Screen { output: io.output, _raw: Raw::enter(io.input), _term: term };
    let _winch = io.watch_resize.then(Winch::install);
    Ok(body())
}

fn stream(conn: &mut Conn, channel: u32, io: &Io) -> Ended {
    let mut carry: Vec<u8> = Vec::new();
    let mut last_key = Instant::now();
    loop {
        if TERMINATED.load(Ordering::SeqCst) {
            return hang_up(conn, channel);
        }
        while let Some(f) = conn.buffered_frame() {
            if let Some(end) = on_frame(conn, f, channel, io) {
                return end;
            }
        }
        let mut fds = [
            libc::pollfd { fd: io.input, events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: conn.stream.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        ];
        // A held key sequence is decided by the clock, so the wait never runs past its deadline.
        let wait = if carry.is_empty() { 250 } else { ESC_WAIT.saturating_sub(last_key.elapsed()).as_millis().max(1) as i32 };
        // SAFETY: two valid pollfd entries.
        let n = unsafe { libc::poll(fds.as_mut_ptr(), 2, wait) };
        if TERMINATED.load(Ordering::SeqCst) {
            return hang_up(conn, channel);
        }
        if WINCH.swap(false, Ordering::SeqCst) {
            let (cols, rows) = size(io.output);
            let _ = conn.send_frame(channel, frame::RESIZE, &[cols.to_le_bytes(), rows.to_le_bytes()].concat());
        }
        if n > 0 && fds[1].revents != 0 {
            if let Err(f) = conn.read_available() {
                return stale_or_failed(f);
            }
        }
        let mut typed_now = false;
        if n > 0 && fds[0].revents != 0 {
            let mut buf = [0u8; 4096];
            // SAFETY: `buf` is valid for 4096 bytes.
            let got = unsafe { libc::read(io.input, buf.as_mut_ptr().cast(), buf.len()) };
            if got < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            // The user's terminal went away: leave the program running.
            if got <= 0 {
                let _ = conn.send_frame(channel, frame::CLOSE, b"");
                return ended(0, "");
            }
            typed_now = true;
            last_key = Instant::now();
            if let Some(end) = on_keys(conn, channel, &mut carry, &buf[..got as usize], false) {
                return end;
            }
        }
        if !typed_now && !carry.is_empty() && last_key.elapsed() >= ESC_WAIT {
            if let Some(end) = on_keys(conn, channel, &mut carry, &[], true) {
                return end;
            }
        }
    }
}

/// SIGTERM: let go of the program (it keeps running) and end with the conventional 128+15.
fn hang_up(conn: &mut Conn, channel: u32) -> Ended {
    let _ = conn.send_frame(channel, frame::CLOSE, b"");
    ended(143, "")
}

/// Keys typed: sent on up to the detach key (none after it), which ends the viewer. A sequence cut
/// off at the end of `fresh` is kept in `carry` for the next read; `flush` sends it as it is.
fn on_keys(conn: &mut Conn, channel: u32, carry: &mut Vec<u8>, fresh: &[u8], flush: bool) -> Option<Ended> {
    let mut input = std::mem::take(carry);
    input.extend_from_slice(fresh);
    if !flush {
        *carry = input.split_off(incomplete_tail(&input));
    }
    let detach = find_detach(&input);
    if let Some(at) = detach {
        input.truncate(at);
    }
    if !input.is_empty() && conn.send_frame(channel, frame::DATA, &input).is_err() {
        return Some(stale("the herdr core went away"));
    }
    if detach.is_some() {
        let _ = conn.send_frame(channel, frame::CLOSE, b"");
        return Some(ended(0, ""));
    }
    None
}

/// Where the detach key starts in `input`: the control byte, a kitty `CSI 92;M[:E]u` (press or
/// repeat, lock keys ignored), or modifyOtherKeys `CSI 27;M;92~`; ctrl and nothing else.
fn find_detach(input: &[u8]) -> Option<usize> {
    let ctrl_only = |mods: &str| mods.parse::<u32>().is_ok_and(|m| m >= 1 && (m - 1) & !(64 | 128) == 4);
    (0..input.len()).find(|&i| {
        if input[i] == DETACH_BYTE {
            return true;
        }
        let Some(rest) = input[i..].strip_prefix(b"\x1b[") else { return false };
        let Some(end) = rest.iter().position(|b| (0x40..=0x7e).contains(b)) else { return false };
        let Ok(params) = std::str::from_utf8(&rest[..end]) else { return false };
        let fields: Vec<&str> = params.split(';').collect();
        match (rest[end], fields.as_slice()) {
            (b'u', [key, mods, ..]) => {
                let (mods, event) = mods.split_once(':').unwrap_or((mods, "1"));
                key.split(':').next() == Some(DETACH_CODE) && ctrl_only(mods) && event != "3"
            }
            (b'~', ["27", mods, key]) => *key == DETACH_CODE && ctrl_only(mods),
            _ => false,
        }
    })
}

/// Where a trailing escape sequence that has not fully arrived starts (`input.len()` when none).
fn incomplete_tail(input: &[u8]) -> usize {
    let mut at = 0;
    while let Some(found) = input[at..].iter().position(|b| *b == 0x1b) {
        let esc = at + found;
        let rest = &input[esc + 1..];
        // How long the sequence after ESC is, if it is all there.
        let len = match rest.first() {
            None => None,
            // CSI: parameters, then one final byte.
            Some(b'[') => rest[1..].iter().position(|b| (0x40..=0x7e).contains(b)).map(|p| p + 2),
            // OSC, DCS, APC: until BEL or ST; a runaway one is let through rather than held forever.
            Some(b']' | b'P' | b'_') => (1..rest.len())
                .find_map(|j| match rest[j] {
                    0x07 => Some(j + 1),
                    0x1b if rest.get(j + 1) == Some(&b'\\') => Some(j + 2),
                    _ => None,
                })
                .or((rest.len() > 512).then_some(rest.len())),
            Some(b'O') => (rest.len() >= 2).then_some(2),
            Some(_) => Some(1),
        };
        match len {
            Some(n) => at = esc + 1 + n,
            None => return esc,
        }
    }
    input.len()
}

fn stale_or_failed(f: Fail) -> Ended {
    match f {
        Fail::Gone(_) => stale("the herdr core went away"),
        other => ended(1, other.why()),
    }
}

/// One frame of the attach stream; Some when it ends the viewer.
fn on_frame(conn: &mut Conn, f: Frame, channel: u32, io: &Io) -> Option<Ended> {
    if f.channel != channel {
        return None;
    }
    match f.kind {
        frame::DATA => {
            if write_all(io.output, &f.payload).is_err() {
                let _ = conn.send_frame(channel, frame::CLOSE, b"");
                return Some(ended(1, "the terminal could not be written to"));
            }
            let credit = (f.payload.len() as u32).to_le_bytes();
            conn.send_frame(channel, frame::CREDIT, &credit).err().map(|_| stale("the herdr core went away"))
        }
        frame::CLOSE => {
            let why: Value = serde_json::from_slice(&f.payload).unwrap_or(Value::Null);
            let reason = why["reason"].as_str().unwrap_or("closed");
            Some(if reason == "exited" { ended(0, "") } else { ended(4, format!("the herdr terminal ended ({reason})")) })
        }
        _ => None,
    }
}

fn write_all(fd: RawFd, mut bytes: &[u8]) -> Result<(), ()> {
    while !bytes.is_empty() {
        // SAFETY: `bytes` is valid for its length.
        let n = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
        if n >= 0 {
            bytes = &bytes[n as usize..];
            continue;
        }
        match std::io::Error::last_os_error().kind() {
            std::io::ErrorKind::Interrupted => {}
            std::io::ErrorKind::WouldBlock => {
                let mut p = libc::pollfd { fd, events: libc::POLLOUT, revents: 0 };
                // SAFETY: one valid pollfd.
                if unsafe { libc::poll(&mut p, 1, 1000) } <= 0 {
                    return Err(());
                }
            }
            _ => return Err(()),
        }
    }
    Ok(())
}

/// (columns, rows) of the terminal on `fd`, 80x24 when it has none.
fn size(fd: RawFd) -> (u16, u16) {
    // SAFETY: `ws` is a plain-data struct the kernel fills in.
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    let ok = unsafe { libc::ioctl(fd, libc::TIOCGWINSZ, &mut ws) } == 0;
    if ok && ws.ws_col > 0 && ws.ws_row > 0 { (ws.ws_col, ws.ws_row) } else { (80, 24) }
}

/// The user's terminal in raw mode; its settings come back when this is dropped, panic included.
struct Raw {
    fd: RawFd,
    saved: libc::termios,
}

impl Raw {
    fn enter(fd: RawFd) -> Option<Raw> {
        // SAFETY: `saved` is filled in by tcgetattr before it is used.
        let mut saved: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::isatty(fd) } == 0 || unsafe { libc::tcgetattr(fd, &mut saved) } != 0 {
            return None;
        }
        let mut raw = saved;
        unsafe {
            libc::cfmakeraw(&mut raw);
            libc::tcsetattr(fd, libc::TCSANOW, &raw);
        }
        Some(Raw { fd, saved })
    }
}

impl Drop for Raw {
    fn drop(&mut self) {
        // SAFETY: `saved` is what tcgetattr returned for this descriptor.
        unsafe { libc::tcsetattr(self.fd, libc::TCSANOW, &self.saved) };
    }
}

/// What the viewer leaves behind on every way out: the terminal is reset (`drop`), then its settings
/// come back (`_raw`), then SIGTERM goes back to what it was (`_term`); fields drop in this order.
struct Screen {
    output: RawFd,
    _raw: Option<Raw>,
    _term: Termination,
}

impl Drop for Screen {
    fn drop(&mut self) {
        let _ = write_all(self.output, RESET);
    }
}

static TERMINATED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_term(_: libc::c_int) {
    TERMINATED.store(true, Ordering::SeqCst);
}

/// SIGTERM noted for the loop; the whole previous action (handler, mask, flags) comes back on drop.
struct Termination(libc::sigaction);

impl Termination {
    fn install() -> Option<Termination> {
        TERMINATED.store(false, Ordering::SeqCst);
        // SAFETY: both structs are plain data; the handler only stores into an atomic.
        unsafe {
            let mut new: libc::sigaction = std::mem::zeroed();
            new.sa_sigaction = on_term as extern "C" fn(libc::c_int) as libc::sighandler_t;
            libc::sigemptyset(&mut new.sa_mask);
            let mut old: libc::sigaction = std::mem::zeroed();
            (libc::sigaction(libc::SIGTERM, &new, &mut old) == 0).then_some(Termination(old))
        }
    }
}

impl Drop for Termination {
    fn drop(&mut self) {
        // SAFETY: restores what `sigaction` returned.
        unsafe { libc::sigaction(libc::SIGTERM, &self.0, std::ptr::null_mut()) };
    }
}

static WINCH: AtomicBool = AtomicBool::new(false);

extern "C" fn on_winch(_: libc::c_int) {
    WINCH.store(true, Ordering::SeqCst);
}

/// SIGWINCH noted for the loop to send a RESIZE; the previous handler comes back on drop.
struct Winch(libc::sighandler_t);

impl Winch {
    fn install() -> Winch {
        // SAFETY: the handler only stores into an atomic.
        Winch(unsafe { libc::signal(libc::SIGWINCH, on_winch as extern "C" fn(libc::c_int) as libc::sighandler_t) })
    }
}

impl Drop for Winch {
    fn drop(&mut self) {
        // SAFETY: restores what `signal` returned.
        unsafe { libc::signal(libc::SIGWINCH, self.0) };
    }
}
