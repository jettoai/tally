//! `tally read` and `tally wait-text`: look at what a window's screen says, without touching it.
//!
//! The Swift CLI resolves the address to a supervisor (the roster is its business) and hands this
//! module the arguments and that answer; everything else is decided here: the arguments, which
//! window's screen is read (sample.rs), what a hit is, the `--json` document and the exit code.
//!
//! `wait-text` looks at the CURRENT screen only (never scrollback, so an old line cannot be a hit),
//! at one sample per 500 ms at most, so text that appears and disappears between two samples is
//! missed. Two commands on the same window at once are not rate-limited against each other.

use crate::herdr_core::{self, World};
use crate::host::{self, HostKind};
use crate::sample::{self, Fail, Sample, Target};
use crate::screen::{self, Needle};
use crate::herdr_tui;
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const SCHEMA_VERSION: u32 = 1;
const SOURCE: &str = "tally_tmux";
const TUI_SOURCE: &str = "herdr_tui";
/// Two samples of one wait start at least this far apart.
pub const MIN_GAP: Duration = Duration::from_millis(500);
/// One reading, both checks included.
pub const SAMPLE_BUDGET: Duration = Duration::from_secs(1);

pub struct Refusal {
    pub state: String,
    pub exit_code: i32,
    pub message: String,
}

/// What the Swift CLI made of `--target`: the supervisor to read, or why there is none.
pub struct Resolution {
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub refusal: Option<Refusal>,
}

pub struct Output {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

enum Command {
    Read { lines: usize, history: usize },
    Wait { timeout: Duration, needle: Needle },
}

struct Request {
    target: String,
    json: bool,
    command: Command,
    /// What the screen came from: `tally_tmux`, or `herdr_tui` once the window turns out to be one.
    source: &'static str,
}

/// What a window's screen is read from.
enum Source {
    Tmux(Target),
    /// A herdr TUI pane: the one on the supervisor's own terminal, found again at every reading, with
    /// the supervisor that published the window checked again before and after each one.
    /// NAMED BLIND SPOT: a supervisor still alive on the same terminal but no longer in its foreground
    /// (Ctrl-Z, then another program in that shell) passes every check while the pane shows that program.
    Tui { state_dir: PathBuf, pid: u32, start: String, socket: PathBuf, tty: String, hint: Option<String>, world: World },
}

impl Source {
    fn open(state_dir: &Path, hosts_dir: &Path, pid: u32, start: &str, world: &World) -> Result<Source, Fail> {
        match Target::open(state_dir, hosts_dir, pid, start) {
            Err(Fail::Unsupported(_)) => {}
            other => return other.map(Source::Tmux),
        }
        let unsupported = || Fail::Unsupported("this window runs in an ordinary terminal or another tmux, which tally cannot read".into());
        let n = host::native_read(state_dir, pid, start).filter(|n| n.kind == HostKind::HerdrTui).ok_or_else(unsupported)?;
        let socket = PathBuf::from(n.socket.as_deref().ok_or_else(unsupported)?);
        let tty = (world.tty_of)(pid).ok_or_else(|| Fail::Failed("the terminal this window runs on could not be identified".into()))?;
        Ok(Source::Tui { state_dir: state_dir.to_path_buf(), pid, start: start.to_string(), socket, tty, hint: n.terminal, world: *world })
    }

    fn sample(&self, history: usize, deadline: Instant) -> Result<Sample, Fail> {
        match self {
            Source::Tmux(t) => sample::sample(t, history, deadline),
            Source::Tui { state_dir, pid, start, socket, tty, hint, world } => {
                let still = || still_this_window(state_dir, *pid, start, socket, tty, world);
                still()?;
                let text = herdr_tui::read_screen(socket, tty, hint.as_deref(), world).map_err(|f| match f {
                    herdr_core::Fail::Refused { kind, message } if kind == "no_pane" || kind == "changed" => Fail::Stale(message),
                    other => Fail::Failed(other.why()),
                })?;
                // A process that is still itself after the reading was itself during it.
                still()?;
                let captured_at_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
                Ok(Sample { screen: screen::rows(text.as_bytes()), history: Vec::new(), history_available: false, captured_at_ms })
            }
        }
    }
}

/// The supervisor that published this window still runs, as itself, on `tty`, and still says the window
/// is that herdr TUI socket: a pane on the same terminal after it left shows someone else's screen.
fn still_this_window(state_dir: &Path, pid: u32, start: &str, socket: &Path, tty: &str, world: &World) -> Result<(), Fail> {
    let published = host::native_read(state_dir, pid, start).is_some_and(|n| n.kind == HostKind::HerdrTui && n.socket.as_deref().map(Path::new) == Some(socket));
    if !published {
        return Err(Fail::Stale("the host this window published changed".into()));
    }
    if (world.start_of)(pid).as_deref() != Some(start) {
        return Err(Fail::Stale("the window's supervisor is no longer running".into()));
    }
    if (world.tty_of)(pid).as_deref() != Some(tty) {
        return Err(Fail::Stale("the window's supervisor is no longer on this terminal".into()));
    }
    Ok(())
}

const READ_USAGE: &str = "usage: tally read --target <address> [--lines 1-200] [--history 0-800] [--json]";
const WAIT_USAGE: &str = "usage: tally wait-text --target <address> [--timeout 1-900] [--json] -- <text>";

fn number(flag: &str, value: Option<&String>, range: std::ops::RangeInclusive<usize>) -> Result<usize, String> {
    value
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|n| range.contains(n))
        .ok_or_else(|| format!("{flag} takes a whole number from {} to {}", range.start(), range.end()))
}

fn parse(verb: &str, args: &[String]) -> Result<Request, String> {
    let waiting = verb == "wait-text";
    let (options, text) = match args.iter().position(|a| a == "--") {
        Some(i) if waiting => (&args[..i], Some(&args[i + 1..])),
        _ => (args, None),
    };
    let (mut target, mut json, mut lines, mut history, mut timeout) = (None, false, 200, 0, 180);
    let mut i = 0;
    while i < options.len() {
        let value = options.get(i + 1);
        match options[i].as_str() {
            "--json" => json = true,
            "--target" if target.is_some() => return Err("--target is given once".into()),
            "--target" => target = Some(value.cloned().ok_or("--target needs an address")?),
            "--lines" if !waiting => lines = number("--lines", value, 1..=200)?,
            "--history" if !waiting => history = number("--history", value, 0..=800)?,
            "--timeout" if waiting => timeout = number("--timeout", value, 1..=900)?,
            other => return Err(format!("unexpected argument {other}")),
        }
        i += if options[i] == "--json" { 1 } else { 2 };
    }
    let target = target.filter(|t| valid_address(t)).ok_or("--target takes a window address such as t7")?;
    let command = if waiting {
        let [text] = text.ok_or("the text to wait for follows `--`")? else {
            return Err("exactly one text follows `--`".into());
        };
        Command::Wait { timeout: Duration::from_secs(timeout as u64), needle: Needle::parse(text)? }
    } else {
        Command::Read { lines, history }
    };
    Ok(Request { target, json, command, source: SOURCE })
}

/// `t` and lowercase base36 with no leading zero that fits a u64: the shape session-send's
/// `address::parse` accepts, so the Swift side and this one refuse the same strings.
pub fn valid_address(text: &str) -> bool {
    text.strip_prefix('t').is_some_and(|n| {
        !n.is_empty()
            && !n.starts_with('0')
            && n.bytes().all(|b| b.is_ascii_digit() || b.is_ascii_lowercase())
            && u64::from_str_radix(n, 36).is_ok()
    })
}

fn finish(req: &Request, exit_code: i32, state: &str, source: bool, fields: Vec<(&str, Value)>, plain: String, why: Option<&str>) -> Output {
    if req.json {
        let mut doc = Map::new();
        doc.insert("schemaVersion".into(), json!(SCHEMA_VERSION));
        doc.insert("state".into(), json!(state));
        doc.insert("target".into(), json!(req.target));
        doc.insert("source".into(), if source { json!(req.source) } else { Value::Null });
        doc.insert("capturedAt".into(), Value::Null);
        if let Some(why) = why {
            doc.insert("reason".into(), json!(why));
        }
        for (k, v) in fields {
            doc.insert(k.into(), v);
        }
        return Output { exit_code, stdout: format!("{}\n", Value::Object(doc)), stderr: String::new() };
    }
    match why {
        Some(why) => Output { exit_code, stdout: String::new(), stderr: format!("{state}: {why}\n") },
        None => Output { exit_code, stdout: plain, stderr: String::new() },
    }
}

fn failure(req: &Request, fail: Fail, fields: Vec<(&str, Value)>) -> Output {
    let (code, state, source, why) = match fail {
        Fail::Unsupported(why) => (7, "unsupported_host", false, why),
        Fail::Stale(why) => (4, "stale_target", true, why),
        Fail::Failed(why) => (1, "observation_failed", true, why),
    };
    finish(req, code, state, source, fields, String::new(), Some(&why))
}

fn usage_failure(verb: &str, args: &[String], why: &str) -> Output {
    let usage = if verb == "wait-text" { WAIT_USAGE } else { READ_USAGE };
    let before_text = args.iter().position(|a| a == "--").map_or(args, |i| &args[..i]);
    if before_text.iter().any(|a| a == "--json") {
        let doc = json!({"schemaVersion": SCHEMA_VERSION, "state": "usage", "target": Value::Null,
                         "source": Value::Null, "capturedAt": Value::Null, "reason": why, "usage": usage});
        return Output { exit_code: 2, stdout: format!("{doc}\n"), stderr: String::new() };
    }
    Output { exit_code: 2, stdout: String::new(), stderr: format!("{why}\n{usage}\n") }
}

/// Run `verb` (`read` or `wait-text`) against an already resolved window.
pub fn run(verb: &str, args: &[String], state_dir: &Path, hosts_dir: &Path, resolution: Resolution) -> Output {
    run_with(verb, args, state_dir, hosts_dir, |_| resolution)
}

/// `run`, with the window chosen by `resolve` from the address the arguments name: the arguments are
/// parsed once, a usage error is answered before anything is resolved, and the address that is
/// resolved is the one the request carries.
pub fn run_with(
    verb: &str,
    args: &[String],
    state_dir: &Path,
    hosts_dir: &Path,
    resolve: impl FnOnce(&str) -> Resolution,
) -> Output {
    run_in(verb, args, state_dir, hosts_dir, resolve, &herdr_core::REAL)
}

/// `run_with`, with `world` answering what the machine says about processes (a test replaces it).
pub fn run_in(
    verb: &str,
    args: &[String],
    state_dir: &Path,
    hosts_dir: &Path,
    resolve: impl FnOnce(&str) -> Resolution,
    world: &World,
) -> Output {
    let started = Instant::now();
    let mut req = match parse(verb, args) {
        Ok(req) => req,
        Err(why) => return usage_failure(verb, args, &why),
    };
    let resolution = resolve(&req.target);
    if let Some(r) = resolution.refusal {
        return finish(&req, r.exit_code, &r.state, false, vec![], String::new(), Some(&r.message));
    }
    let target = match Source::open(state_dir, hosts_dir, resolution.supervisor_pid, &resolution.supervisor_start, world) {
        Ok(t) => t,
        Err(fail) => return failure(&req, fail, vec![]),
    };
    if matches!(target, Source::Tui { .. }) {
        req.source = TUI_SOURCE;
    }
    match &req.command {
        Command::Read { lines, history } => read(&req, &target, *lines, *history, started),
        Command::Wait { timeout, needle } => wait(&req, &target, needle, started + *timeout, started),
    }
}

fn read(req: &Request, target: &Source, lines: usize, history: usize, started: Instant) -> Output {
    let s = match target.sample(history, started + SAMPLE_BUDGET * 2) {
        Ok(s) => s,
        Err(fail) => return failure(req, fail, vec![]),
    };
    let fit = screen::fit(s.screen, s.history, lines, history);
    let plain: String = fit.history.iter().chain(&fit.screen).map(|r| format!("{r}\n")).collect();
    let fields = vec![
        ("capturedAt", json!(s.captured_at_ms as u64)),
        ("screen", json!(fit.screen)),
        ("history", json!(fit.history)),
        ("truncated", json!(fit.truncated)),
        ("historyAvailable", json!(s.history_available)),
    ];
    finish(req, 0, "ok", true, fields, plain, None)
}

fn wait(req: &Request, target: &Source, needle: &Needle, deadline: Instant, started: Instant) -> Output {
    let mut captured_at: Option<u64> = None;
    let elapsed = || json!(started.elapsed().as_millis() as u64);
    loop {
        let begun = Instant::now();
        match target.sample(0, deadline.min(begun + SAMPLE_BUDGET)) {
            Ok(s) => {
                captured_at = Some(s.captured_at_ms as u64);
                if let Some(line) = screen::first_match(&s.screen, needle) {
                    let fields = vec![("capturedAt", json!(captured_at)), ("elapsedMs", elapsed()), ("line", json!(line))];
                    return finish(req, 0, "matched", true, fields, format!("{line}\n"), None);
                }
            }
            // A reading that ran out of the whole wait's time is the wait ending, not a failure.
            Err(Fail::Failed(_)) if Instant::now() >= deadline => break,
            Err(fail) => return failure(req, fail, vec![("elapsedMs", elapsed())]),
        }
        // The next sample starts 500 ms after this one began; a wait never ends before its time.
        let next = (begun + MIN_GAP).min(deadline);
        std::thread::sleep(next.saturating_duration_since(Instant::now()));
        if next >= deadline {
            break;
        }
    }
    let fields = vec![("capturedAt", json!(captured_at)), ("elapsedMs", elapsed())];
    finish(req, 124, "timed_out", true, fields, String::new(), Some("the text did not appear on the screen before the time ran out"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn read_takes_its_options_and_rejects_everything_else() {
        let r = parse("read", &a(&["--target", "t7", "--lines", "50", "--history", "800", "--json"])).unwrap();
        assert!(r.json && r.target == "t7");
        assert!(matches!(r.command, Command::Read { lines: 50, history: 800 }));
        for bad in [
            &["--target", "t7", "--lines", "0"][..],
            &["--target", "t7", "--lines", "201"],
            &["--target", "t7", "--history", "801"],
            &["--target", "t7", "--timeout", "5"],
            &["--target", "7"],
            &["--target", "T7"],
            &["--lines", "5"],
            &["--target"],
            &["--target", "t7", "extra"],
            &["--target", "t7", "--target", "t8"],
            &["--target", "t7", "--target", "t7"],
            &["--target", "t0"],
            &["--target", "t01"],
            &["--target", "t3w5e11264sgsg"],
        ] {
            assert!(parse("read", &a(bad)).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn wait_text_takes_exactly_one_text_after_a_bare_double_dash_even_when_it_looks_like_a_flag() {
        let r = parse("wait-text", &a(&["--target", "t7", "--timeout", "900", "--", "--help"])).unwrap();
        assert!(matches!(r.command, Command::Wait { timeout, .. } if timeout == Duration::from_secs(900)));
        assert!(matches!(parse("wait-text", &a(&["--target", "t7", "--", "x"])).unwrap().command, Command::Wait { timeout, .. } if timeout == Duration::from_secs(180)));
        let after = parse("wait-text", &a(&["--target", "t7", "--", "--target"])).unwrap();
        assert!(after.target == "t7" && matches!(after.command, Command::Wait { .. }));
        for bad in [
            &["--target", "t7"][..],
            &["--target", "t7", "--"],
            &["--target", "t7", "--", "a", "b"],
            &["--target", "t7", "--", ""],
            &["--target", "t7", "--", "a\nb"],
            &["--target", "t7", "x"],
            &["--target", "t7", "--timeout", "0", "--", "x"],
            &["--target", "t7", "--timeout", "901", "--", "x"],
            &["--target", "t7", "--lines", "3", "--", "x"],
            &["--target", "t7", "--target", "t8", "--", "x"],
            &["--target", "t7", "--target", "t7", "--", "x"],
        ] {
            assert!(parse("wait-text", &a(bad)).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn an_address_is_t_and_lowercase_base36() {
        assert!(valid_address("t7") && valid_address("t1z") && !valid_address("t") && !valid_address("t7 ") && !valid_address("%7"));
        assert!(!valid_address("t0") && !valid_address("t01") && !valid_address("t3w5e11264sgsg") && valid_address("t3w5e11264sgsf"));
    }

    #[test]
    fn the_address_that_is_resolved_is_the_one_the_request_names_and_a_usage_error_resolves_nothing() {
        let dir = Path::new("/nonexistent");
        let mut asked: Vec<String> = vec![];
        let none = |asked: &mut Vec<String>, t: &str| {
            asked.push(t.to_string());
            Resolution {
                supervisor_pid: 0,
                supervisor_start: String::new(),
                refusal: Some(Refusal { state: "not_found".into(), exit_code: 3, message: "none".into() }),
            }
        };
        let o = run_with("read", &a(&["--json", "--target", "t7"]), dir, dir, |t| none(&mut asked, t));
        assert_eq!((o.exit_code, asked.clone()), (3, vec!["t7".to_string()]));
        for bad in [&["--target", "7"][..], &["--target", "t7", "--target", "t8"], &["--target"]] {
            let o = run_with("read", &a(bad), dir, dir, |t| none(&mut asked, t));
            assert_eq!(o.exit_code, 2, "{bad:?}");
        }
        assert_eq!(asked, vec!["t7".to_string()], "a usage error must not reach the resolver");
    }

    #[test]
    fn a_usage_error_is_one_json_document_under_json_and_stderr_text_otherwise() {
        let o = usage_failure("read", &a(&["--json"]), "nope");
        assert_eq!(o.exit_code, 2);
        let v: Value = serde_json::from_str(&o.stdout).unwrap();
        assert_eq!((v["state"].as_str(), v["schemaVersion"].as_u64()), (Some("usage"), Some(1)));
        let o = usage_failure("wait-text", &a(&["--", "--json"]), "nope");
        assert!(o.stdout.is_empty() && o.stderr.contains("usage: tally wait-text"));
    }
}
