//! A stand-in for the Claude Code CLI for the cap resume replay (`tally-ptycheck cap-resume`). Never
//! talks to a service. It draws what the real one draws at the moments that matter (an ownership
//! dialog on a resumed conversation, an empty composer, a draft, a permission box), writes transcripts
//! the supervisor can bind, and reports NOTHING about itself (no registry, no hooks), which is exactly
//! the `notReporting` child of the two failures this replays. Every key it receives and every line it
//! is handed is appended to `$FAKE_EVENTS`.
//!
//! `FAKE_AFTER_COPY` picks what it draws once the conversation is copied: `composer` (default),
//! `draft` (a half typed prompt in the composer), `draft-clear` (the same, but the draft goes away when
//! `$FAKE_READY/clear-draft` exists and a line then sends), `permission` (a permission box, no composer).
//! `FAKE_REGISTRY=real` reports `waiting` while the dialog is up and `idle` after the copy.
//! `FAKE_LOGIN` overrides the address the dialog prints for this account.
//! `FAKE_RESUME_EXIT=exit:<code>|kill9` ends a RESUMED child at once (jettoai/tally#29).

use std::io::{Read, Write};
use std::path::{Path, PathBuf};

static COPIED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static TYPED: std::sync::Mutex<String> = std::sync::Mutex::new(String::new());
static CLEARED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn events(line: &str) {
    if let Ok(path) = std::env::var("FAKE_EVENTS") {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{line}");
        }
    }
}

fn now() -> String {
    now_at(0)
}

/// The clock `offset` seconds from now: the copied history of a conversation keeps the times it was written at.
fn now_at(offset: i64) -> String {
    // SAFETY: time/gmtime_r/strftime with valid buffers.
    unsafe {
        let t = libc::time(std::ptr::null_mut()) + offset as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        libc::gmtime_r(&t, &mut tm);
        let mut buf = [0u8; 40];
        let n = libc::strftime(buf.as_mut_ptr().cast(), buf.len(), c"%Y-%m-%dT%H:%M:%S.000Z".as_ptr(), &tm);
        String::from_utf8_lossy(&buf[..n]).into_owned()
    }
}

fn json_str(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn uuid(seed: u64) -> String {
    let n = seed ^ (std::process::id() as u64) << 20;
    format!("{:08x}-0000-4000-8000-{:012x}", (n >> 8) as u32, n & 0xffff_ffff_ffff)
}

pub(crate) fn slug(cwd: &Path) -> String {
    cwd.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}

fn email_of(config: &Path) -> Option<String> {
    let text = std::fs::read_to_string(config.join(".claude.json")).ok()?;
    let at = text.find("\"emailAddress\"")?;
    let rest = &text[at..];
    let start = rest.find(':')? + 1;
    let q1 = rest[start..].find('"')? + start + 1;
    let q2 = rest[q1..].find('"')? + q1;
    Some(rest[q1..q2].to_string())
}

fn user_line(cwd: &Path, id: &str, text: &str, fork: Option<&str>) -> String {
    let mark = fork.map(|f| format!(",\"forkedFrom\":{{\"sessionId\":\"{f}\"}}")).unwrap_or_default();
    format!(
        "{{\"type\":\"user\",\"cwd\":{},\"sessionId\":\"{id}\",\"timestamp\":\"{}\",\"isSidechain\":false,\"message\":{{\"role\":\"user\",\"content\":{}}}{mark}}}\n",
        json_str(&cwd.to_string_lossy()), if fork.is_some() { now_at(-3600) } else { now() }, json_str(text)
    )
}

fn assistant_line(cwd: &Path, id: &str, text: &str, fork: Option<&str>) -> String {
    let mark = fork.map(|f| format!(",\"forkedFrom\":{{\"sessionId\":\"{f}\"}}")).unwrap_or_default();
    // `FAKE_USAGE=1` gives the turn a token reading, which is what makes a supervisor publish its context.
    let usage = if std::env::var("FAKE_USAGE").is_ok_and(|v| v == "1") { ",\"usage\":{\"input_tokens\":1000,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0,\"output_tokens\":5}" } else { "" };
    format!(
        "{{\"type\":\"assistant\",\"cwd\":{},\"sessionId\":\"{id}\",\"timestamp\":\"{}\",\"isSidechain\":false,\"message\":{{\"role\":\"assistant\",\"model\":\"claude-fake\",\"content\":[{{\"type\":\"text\",\"text\":{}}}]{usage}}}{mark}}}\n",
        json_str(&cwd.to_string_lossy()), if fork.is_some() { now_at(-3600) } else { now() }, json_str(text)
    )
}

/// `FAKE_STATUSLINE=1`: render the status line the way Claude Code does, every two seconds, so the
/// supervisor holds this process's own report of its conversation to check against its pid and start
/// time (jettoai/tally#29 package C1: a supervisor records where a conversation ran only on that).
fn render_status_line(cwd: &Path, session: &str, transcript: &Path) {
    use std::process::{Command, Stdio};
    let json = format!("{{\"session_id\":\"{session}\",\"cwd\":{},\"transcript_path\":{}}}", json_str(&cwd.to_string_lossy()), json_str(&transcript.to_string_lossy()));
    std::thread::spawn(move || loop {
        if let Ok(mut c) = Command::new("tally").arg("statusline").stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() {
            if let Some(mut stdin) = c.stdin.take() {
                let _ = stdin.write_all(json.as_bytes());
            }
            let _ = c.wait();
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    });
}

/// `FAKE_SESSIONSTART=1`: run the SessionStart hook found in this process's own `--settings` argument,
/// with the input Claude Code gives it, and wait for it (a SessionStart hook runs before the first prompt).
fn run_session_start_hook(args: &[String], cwd: &Path, session: &str, transcript: &Path, source: &str) {
    let input = format!("{{\"session_id\":\"{session}\",\"transcript_path\":{},\"cwd\":{},\"hook_event_name\":\"SessionStart\",\"source\":\"{source}\"}}", json_str(&transcript.to_string_lossy()), json_str(&cwd.to_string_lossy()));
    let config = std::env::var("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_default();
    match crate::fake_hook_control::run_handlers(args, cwd, &config, input.as_bytes(), 0, &[]) {
        None => {}
        Some(codes) if codes.is_empty() => events("session-start-hook none"),
        Some(codes) => codes.iter().for_each(|rc| events(&format!("session-start-hook source={source} rc={rc}"))),
    }
}

/// The conversation copied into this account (`original` under this child's own id), and, with `FAKE_SESSIONSTART=1`,
/// what Claude Code then reports: a resume of it. `FAKE_B_LATE=1` holds that report back until `$FAKE_READY/b-report`
/// exists; it runs beside the key loop, so anything typed meanwhile is seen as it is.
fn copy_in(args: &[String], cwd: &Path, session: &str, transcript: &Path, original: &str) {
    append(transcript, &format!("{{\"type\":\"session-owner\",\"sessionId\":\"{session}\",\"timestamp\":\"{}\"}}\n", now()));
    append(transcript, &user_line(cwd, session, "hello", Some(original)));
    append(transcript, &assistant_line(cwd, session, "hi", Some(original)));
    events("copied");
    if std::env::var("FAKE_SESSIONSTART").is_ok_and(|v| v == "1") {
        let (args, cwd, session, transcript) = (args.to_vec(), cwd.to_path_buf(), session.to_string(), transcript.to_path_buf());
        let (late, ready) = (std::env::var("FAKE_B_LATE").is_ok_and(|v| v == "1"), std::env::var("FAKE_READY").unwrap_or_default());
        std::thread::spawn(move || {
            while late && !Path::new(&ready).join("b-report").exists() {
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            run_session_start_hook(&args, &cwd, &session, &transcript, "resume");
        });
    }
}

fn append(path: &Path, text: &str) {
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = f.write_all(text.as_bytes());
    }
}

fn raw_mode() {
    // must stay a blocking read; a timed read re-stamps the terminal's atime on every poll, and the
    // supervisor then reads somebody typing forever (TallyCLI/KeyboardIdle.swift, "One reader shape would defeat this").
    // SAFETY: termios on our own stdin.
    unsafe {
        let mut t: libc::termios = std::mem::zeroed();
        if libc::tcgetattr(0, &mut t) == 0 {
            libc::cfmakeraw(&mut t);
            libc::tcsetattr(0, libc::TCSANOW, &t);
        }
    }
}

fn draw(screen: &str) {
    // Redrawn in place (home, each line then erase-to-end, erase below), like the real one: a clear
    // before every frame would let a screen read land on a blank pane.
    let mut out = std::io::stdout();
    let _ = out.write_all(b"\x1b[H");
    for line in screen.lines() {
        let _ = out.write_all(line.as_bytes());
        let _ = out.write_all(b"\x1b[K\r\n");
    }
    let _ = out.write_all(b"\x1b[J");
    let _ = out.flush();
}

/// The composer as Claude Code 2.1.3xx draws it: an upper rule carrying the conversation's title, the
/// prompt with a no-break space after it, a lower rule of `─` alone, and a 6-line footer whose last line
/// is a clock that changes every second.
fn composer(note: &str, typed: &str) -> String {
    let title = "─".repeat(60) + " 修正登入流程，順便清理 (draft) ─";
    let rule = "─".repeat(80);
    // SAFETY: time with a null pointer.
    let tick = unsafe { libc::time(std::ptr::null_mut()) } % 1000;
    format!("⏺ {note}\n\n{title}\n❯\u{a0}{typed}\n{rule}\n  …/cwd  main* | Opus 5.5 medium | ctx 0%\n  ✦ Tally · acct session\n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n  background tasks: 2\n  · build  0:{tick:03}\n  · tests  0:{:03}", tick + 7)
}

#[derive(PartialEq, Clone, Copy)]
enum Stage {
    Ask,
    Confirm,
    Copied,
}

pub fn main() -> ! {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let home = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    let config = std::env::var("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_else(|_| home.join(".claude"));
    let cwd = std::env::current_dir().unwrap_or_default();
    let folder = config.join("projects").join(slug(&cwd));
    let _ = std::fs::create_dir_all(&folder);
    // Like the real CLI's `[value]`: a flag after a bare `--resume` is a flag, not the id (jettoai/tally#30).
    let resume = args.iter().enumerate().find_map(|(i, a)| match a.strip_prefix("--resume=") {
        Some(v) if !v.is_empty() => Some(v.to_string()),
        _ if a == "--resume" => args.get(i + 1).filter(|v| !v.starts_with('-')).cloned(),
        _ => None,
    });
    // The whole argv as JSON closes the line, so a case can state exactly what a relaunch handed the child.
    let argv_json = format!("[{}]", args.iter().map(|a| json_str(a)).collect::<Vec<_>>().join(","));
    events(&format!("start pid={} config={} resume={} args={argv_json}", std::process::id(), config.display(), resume.as_deref().unwrap_or("-")));
    // A bare `--resume` is Claude Code's conversation menu: no conversation exists until somebody picks one
    // (`$FAKE_READY/pick` holding its id, standing in for the person), so nothing is written before that.
    let picker = resume.is_none() && args.iter().any(|a| a == "--resume");
    if let Ok(dir) = std::env::var("FAKE_READY") {
        let _ = std::fs::write(Path::new(&dir).join(format!("{}.txt", std::process::id())), format!("{}\n{}", config.display(), args.join(" ")));
    }
    // `FAKE_RESUME_EXIT` makes a RESUMED child end at once (issue #29): `exit:<code>`, or `kill9` after it
    // entered the alternate screen, which a SIGKILL leaves the terminal in.
    if let (Some(_), Ok(mode)) = (resume.as_ref(), std::env::var("FAKE_RESUME_EXIT")) {
        if let Some(code) = mode.strip_prefix("exit:").and_then(|c| c.parse::<i32>().ok()) {
            std::process::exit(code);
        }
        if mode == "kill9" {
            let _ = std::io::stdout().write_all(b"\x1b[?1049h");
            let _ = std::io::stdout().flush();
            // SAFETY: raising a signal on ourselves.
            unsafe { libc::raise(libc::SIGKILL) };
        }
    }
    // SAFETY: handlers only exit.
    unsafe {
        libc::signal(libc::SIGTERM, libc::SIG_DFL);
        libc::signal(libc::SIGHUP, libc::SIG_DFL);
    }
    // The registry a real child keeps, readable but with a status word the board has no reading for,
    // so the window state reads as unreported (`notReporting`) while a registry reading exists.
    let _ = std::fs::create_dir_all(config.join("sessions"));
    // `FAKE_REGISTRY=real` writes the words a real child does: `waiting` while the ownership dialog is up,
    // `idle` once the conversation is copied (what 37 of 38 real resumes since 12-01 saw).
    let real_registry = std::env::var("FAKE_REGISTRY").is_ok_and(|v| v == "real");
    let registry = config.join("sessions").join(format!("{}.json", std::process::id()));
    let set_status = |status: &str| {
        let _ = std::fs::write(&registry, format!("{{\"pid\":{},\"status\":\"{status}\",\"version\":\"2.1.300\"}}", std::process::id()));
    };
    set_status(if real_registry && resume.is_some() { "waiting" } else { "starting" });
    raw_mode();
    let login = std::env::var("FAKE_LOGIN").ok().or_else(|| email_of(&config)).unwrap_or_else(|| "nobody@example.test".into());
    let mut session = uuid(1);
    let mut transcript = folder.join(format!("{session}.jsonl"));
    let mut fork: Option<String> = None;
    let mut stage = Stage::Copied;
    let mut started = "another account".to_string();
    // `--resume daily` names a conversation by NAME. Claude Code resumes it in place and writes under the
    // conversation's own id, never under the name: `$FAKE_NAME_ID` is that id, its file already exists, and
    // `$FAKE_NAME_LATE=1` holds the first write back until `$FAKE_READY/write` appears.
    let by_name = resume.as_ref().filter(|r| r.len() != 36).and(std::env::var("FAKE_NAME_ID").ok());
    // `FAKE_CTL=1` (fake_hook_control.rs): a window told which conversation to open writes and reports nothing by itself.
    let ctl = std::env::var("FAKE_CTL").is_ok_and(|v| v == "1");
    let quiet = ctl && crate::fake_hook_control::quiet_start(&config, &args);
    if quiet {
        if let Some(id) = resume.clone().filter(|r| r.len() == 36) {
            session = id;
            transcript = folder.join(format!("{session}.jsonl"));
        }
    } else if let Some(id) = by_name {
        session = id;
        transcript = folder.join(format!("{session}.jsonl"));
        let (path, cwd, id, ready) = (transcript.clone(), cwd.clone(), session.clone(), std::env::var("FAKE_READY").unwrap_or_default());
        let late = std::env::var("FAKE_NAME_LATE").is_ok_and(|v| v == "1");
        std::thread::spawn(move || {
            while late && !Path::new(&ready).join("write").exists() {
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            append(&path, &user_line(&cwd, &id, "back again", None));
            append(&path, &assistant_line(&cwd, &id, "welcome back", None));
        });
    } else if let Some(original) = resume.clone() {
        // The account the conversation was started on: the sibling config home that holds its transcript.
        if let Ok(entries) = std::fs::read_dir(&home) {
            for e in entries.flatten() {
                let p = e.path();
                if p != config && p.join("projects").join(slug(&cwd)).join(format!("{original}.jsonl")).exists() {
                    if let Some(mail) = email_of(&p) {
                        started = mail;
                    }
                }
            }
        }
        stage = Stage::Ask;
        session = uuid(2);
        transcript = folder.join(format!("{session}.jsonl"));
        // A control window skips the ownership dialog (nobody is there to answer it) unless `FAKE_DIALOG=1`.
        if ctl && !std::env::var("FAKE_DIALOG").is_ok_and(|v| v == "1") {
            stage = Stage::Copied;
            copy_in(&args, &cwd, &session, &transcript, &original);
        }
        fork = Some(original);
    } else if picker {
        let (ready, folder, cwd) = (std::env::var("FAKE_READY").unwrap_or_default(), folder.clone(), cwd.clone());
        let statusline = std::env::var("FAKE_STATUSLINE").is_ok_and(|v| v == "1");
        std::thread::spawn(move || loop {
            std::thread::sleep(std::time::Duration::from_millis(200));
            if let Ok(id) = std::fs::read_to_string(Path::new(&ready).join("pick")) {
                let id = id.trim().to_string();
                events(&format!("picked conversation {id}"));
                if statusline {
                    render_status_line(&cwd, &id, &folder.join(format!("{id}.jsonl")));
                }
                break;
            }
        });
    } else {
        // `FAKE_NO_FILE=1`: a window that has written nothing yet (no transcript for anyone to guess from).
        let no_file = std::env::var("FAKE_NO_FILE").is_ok_and(|v| v == "1");
        if !no_file {
            append(&transcript, &user_line(&cwd, &session, "hello", None));
            append(&transcript, &assistant_line(&cwd, &session, "hi", None));
        }
        if std::env::var("FAKE_SESSIONSTART").is_ok_and(|v| v == "1") {
            run_session_start_hook(&args, &cwd, &session, &transcript, "startup");
            // `FAKE_CLEAR_ON=1`: a `/clear` when `$FAKE_READY/clear-now` appears: a new conversation with its
            // own file, announced through the same hook (source `clear`), then `$FAKE_READY/cleared`.
            if std::env::var("FAKE_CLEAR_ON").is_ok_and(|v| v == "1") {
                let (args, cwd, folder, ready) = (args.clone(), cwd.clone(), folder.clone(), std::env::var("FAKE_READY").unwrap_or_default());
                std::thread::spawn(move || {
                    while !Path::new(&ready).join("clear-now").exists() {
                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                    let fresh = uuid(9);
                    let file = folder.join(format!("{fresh}.jsonl"));
                    // `FAKE_CLEAR_LATE=1`: the report comes first and the file only when `$FAKE_READY/write-clear` appears.
                    let late = std::env::var("FAKE_CLEAR_LATE").is_ok_and(|v| v == "1");
                    let write = || {
                        append(&file, &user_line(&cwd, &fresh, "after the clear", None));
                        append(&file, &assistant_line(&cwd, &fresh, "cleared", None));
                    };
                    if !late {
                        write();
                    }
                    run_session_start_hook(&args, &cwd, &fresh, &file, "clear");
                    events(&format!("cleared id={fresh}"));
                    let _ = std::fs::write(Path::new(&ready).join("cleared"), &fresh);
                    if late {
                        while !Path::new(&ready).join("write-clear").exists() {
                            std::thread::sleep(std::time::Duration::from_millis(100));
                        }
                        write();
                    }
                });
            }
        } else if std::env::var("FAKE_STATUSLINE").is_ok_and(|v| v == "1") {
            render_status_line(&cwd, &session, &transcript);
        } else {
            // A late report: the status line starts when `$FAKE_READY/report` appears (the window's own
            // channel coming up after the supervisor has already had to decide without it).
            let (ready, cwd, session, transcript) = (std::env::var("FAKE_READY").unwrap_or_default(), cwd.clone(), session.clone(), transcript.clone());
            std::thread::spawn(move || loop {
                std::thread::sleep(std::time::Duration::from_millis(200));
                if Path::new(&ready).join("report").exists() {
                    render_status_line(&cwd, &session, &transcript);
                    break;
                }
            });
        }
    }
    if ctl {
        crate::fake_hook_control::start_poller(args.clone(), cwd.clone(), config.clone());
        events(&format!("session id={session} path={}", transcript.display()));
    }
    let rows = ["Exit Claude Code".to_string(), "Change login".to_string(), format!("Copy to {login} and continue")];
    let confirm_rows = ["Continue", "Go Back"];
    let (mut cursor, mut confirm_cursor) = (0usize, 1usize);
    let after = std::env::var("FAKE_AFTER_COPY").unwrap_or_else(|_| "composer".into());
    let mut typed = String::new();
    let render = |stage: Stage, cursor: usize, confirm_cursor: usize, typed: &str| -> String {
        let rule = "─".repeat(80);
        match stage {
            Stage::Ask => {
                let mut v = vec!["⏺ Done.".to_string(), rule, "  This session belongs to another account".into(), format!("  Started as    {started}"), format!("  Logged in as  {login}")];
                v.extend(rows.iter().enumerate().map(|(i, r)| format!("{}{}", if i == cursor { "  ❯ " } else { "    " }, r)));
                v.push("  Enter to confirm · Esc to exit".into());
                v.join("\n")
            }
            Stage::Confirm => {
                let mut v = vec!["⏺ Done.".to_string(), rule, format!("  Copy this session to {login}?"),
                    "  Continuing this conversation in a new account shares its history, including the files that Claude read, with that account.".into()];
                v.extend(confirm_rows.iter().enumerate().map(|(i, r)| format!("{}{}", if i == confirm_cursor { "  ❯ " } else { "    " }, r)));
                v.join("\n")
            }
            Stage::Copied if after == "permission" => "⏺ Bash(rm -rf build)\n  Do you want to proceed?\n  ❯ 1. Yes\n    2. No\n\n  Esc to cancel".to_string(),
            Stage::Copied => composer(if fork.is_some() { "Resumed." } else { "Ready." }, typed),
        }
    };
    draw(&render(stage, cursor, confirm_cursor, &typed));
    // The footer clock of the real composer changes every second: redraw it from a ticker once copied.
    std::thread::spawn(|| loop {
        std::thread::sleep(std::time::Duration::from_secs(1));
        if COPIED.load(std::sync::atomic::Ordering::Relaxed) {
            let mut shown = TYPED.lock().unwrap();
            // The replayer may not press a key, so it drops a file; the draft goes away once.
            if Path::new(&std::env::var("FAKE_READY").unwrap_or_default()).join("clear-draft").exists() && !CLEARED.swap(true, std::sync::atomic::Ordering::Relaxed) {
                shown.clear();
            }
            draw(&composer("Resumed.", &shown));
        }
    });
    let mut stdin = std::io::stdin();
    let mut pending: Vec<u8> = vec![];
    let mut buf = [0u8; 256];
    loop {
        let n = match stdin.read(&mut buf) {
            Ok(n) if n > 0 => n,
            _ => {
                std::thread::sleep(std::time::Duration::from_millis(200));
                continue;
            }
        };
        for &b in &buf[..n] {
            // The ticker may have cleared the draft from outside since the last key.
            typed = TYPED.lock().unwrap().clone();
            events(&format!("key {b}"));
            pending.push(b);
            // A CSI sequence (arrows, bracketed paste markers) is one key: wait for its final byte.
            let csi = pending.len() >= 2 && pending[0] == 0x1b && pending[1] == 0x5b;
            if pending == [0x1b] || (csi && (pending.len() == 2 || !(0x40..=0x7e).contains(&b))) {
                continue;
            }
            let key = std::mem::take(&mut pending);
            match (stage, key.as_slice()) {
                (Stage::Ask, [0x1b, 0x5b, 0x42]) | (Stage::Ask, [0x0e]) => cursor = (cursor + 1).min(rows.len() - 1),
                (Stage::Ask, [0x1b, 0x5b, 0x41]) | (Stage::Ask, [0x10]) => cursor = cursor.saturating_sub(1),
                (Stage::Confirm, [0x1b, 0x5b, 0x42]) | (Stage::Confirm, [0x0e]) => confirm_cursor = (confirm_cursor + 1).min(1),
                (Stage::Confirm, [0x1b, 0x5b, 0x41]) | (Stage::Confirm, [0x10]) => confirm_cursor = confirm_cursor.saturating_sub(1),
                (Stage::Ask, [13]) => {
                    events(&format!("picked {}", rows[cursor]));
                    if rows[cursor].starts_with("Copy to") {
                        stage = Stage::Confirm;
                    } else if cursor == 0 {
                        events("exit");
                        std::process::exit(0);
                    }
                }
                (Stage::Confirm, [13]) => {
                    events(&format!("picked {}", confirm_rows[confirm_cursor]));
                    stage = if confirm_cursor == 0 { Stage::Copied } else { Stage::Ask };
                    if stage == Stage::Copied {
                        copy_in(&args, &cwd, &session, &transcript, &fork.clone().unwrap_or_default());
                        // A resumed child reports the copied conversation once it exists, as Claude Code does on every refresh.
                        if std::env::var("FAKE_STATUSLINE").is_ok_and(|v| v == "1") {
                            render_status_line(&cwd, &session, &transcript);
                        }
                        if real_registry {
                            set_status("idle");
                        }
                        if after == "draft" || after == "draft-clear" {
                            typed = "half a sente".into();
                        }
                    }
                }
                (Stage::Copied, [13]) if !typed.is_empty() && after != "draft" => {
                    events(&format!("line {typed}"));
                    append(&transcript, &user_line(&cwd, &session, &typed, None));
                    typed.clear();
                    draw(&composer("Working...", ""));
                    std::thread::sleep(std::time::Duration::from_secs(1));
                    append(&transcript, &assistant_line(&cwd, &session, "Continuing the work.", None));
                    events("answered");
                }
                (Stage::Copied, [c]) if *c >= 0x20 && *c < 0x7f && after != "permission" => typed.push(*c as char),
                (_, [0x1b, x, ..]) if *x != 0x5b => events("escape"),
                _ => {}
            }
            draw(&render(stage, cursor, confirm_cursor, &typed));
            COPIED.store(stage == Stage::Copied && after != "permission", std::sync::atomic::Ordering::Relaxed);
            *TYPED.lock().unwrap() = typed.clone();
        }
    }
}
