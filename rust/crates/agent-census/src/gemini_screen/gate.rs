//! The gate in front of any typing into a Gemini window. It only ever answers "yes, sure it is idle"
//! or a refusal with a code; it types nothing and sends nothing itself.
//!
//! A YES NEEDS EVERY ONE OF: an interactive Gemini on a herdr TUI host; a version with a recorded
//! screen layout, read from the install the live process was started from (not from whatever the
//! path points at now); a screen read that passed the same checks as `session list --all` (same
//! pane, same start time and terminal before and after, foreground, untruncated, not scrolled back,
//! inside the deadline); no working or blocked reading; and an empty input box with the idle hint
//! (`compose`). "The manifest matched nothing" is never a yes.

use super::compose::{self, Compose};
use super::{read_verdict, Screens};
use crate::catalog::{Kind, Provider};
use crate::proc::Probe;
use crate::Agent;
use session_provider::State;
use std::cell::RefCell;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::time::Instant;

/// The versions whose screens are recorded in `tests/fixtures/`.
pub const SUPPORTED: [&str; 1] = ["0.35.3"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Refusal(pub &'static str);

impl Refusal {
    /// One line a person can act on; nothing was typed in any of these cases.
    pub fn sentence(&self) -> &'static str {
        match self.0 {
            "not_herdr_gemini" => "nothing was typed: this is not an interactive Gemini in a herdr pane",
            "version_unknown" => "nothing was typed: could not establish which Gemini version this window runs",
            "version_unsupported" => "nothing was typed: this Gemini version has no recorded screen layout (supported: 0.35.3)",
            "empty" => "nothing was typed: the line is empty",
            "too_long" => "nothing was typed: the line is longer than 200 bytes",
            "control_character" => "nothing was typed: the line has a control character or a line break; one plain line only",
            "bang_prefix" => "nothing was typed: a line starting with ! would run as a shell command in Gemini",
            "odd_spacing" => "nothing was typed: the line starts or ends with a space or has two spaces in a row",
            "working" => "nothing was typed: Gemini is working",
            "blocked" => "nothing was typed: Gemini is asking for permission",
            "draft" => "nothing was typed: the input box already holds text",
            "shell_mode" => "nothing was typed: the input box is in shell mode",
            "no_hint" => "nothing was typed: the screen does not show Gemini idle (no \"? for shortcuts\")",
            "no_composer" => "nothing was typed: the input box was not found at the bottom of the screen",
            "unreadable" => "nothing was typed: the input box holds something this layout does not explain",
            "terminal_changed" => "nothing was typed: the window changed hands while it was read",
            "no_herdr_socket" => "nothing was typed: the window does not say which herdr it runs in",
            "no_sample" | "deadline" => "nothing was typed: the screen could not be read in time",
            "no_screen" => "nothing was typed: herdr did not answer for this window",
            "not_foreground" => "nothing was typed: Gemini is not the program in the foreground of its pane",
            "screen_not_trusted" => "nothing was typed: the screen was cut short, scrolled back or too large to trust",
            "stale" => "nothing was typed: the screen reading was too old",
            _ => "nothing was typed: the window could not be shown idle",
        }
    }
}

/// Where the version of the install a live process runs from is read.
pub trait Installed {
    /// The version of the `@google/gemini-cli` package `script` belongs to. `started_us` is the
    /// process's kernel start time: a package file changed after it is not what the process loaded.
    fn version(&self, script: &str, started_us: i64) -> Result<String, &'static str>;
}

pub struct OnDisk;

const MAX_HOPS: usize = 40;

fn changed_us(m: &std::fs::Metadata) -> i64 {
    m.ctime().saturating_mul(1_000_000).saturating_add(m.ctime_nsec() / 1000)
}

/// `script` with every link on the way followed one at a time, as the process followed them when it
/// started: a link made or changed after `started_us` (its own ctime, which cannot be set back) is
/// not what the process went through, so the answer is no answer. Links to directories count; the
/// directories themselves do not (a new file in `/opt` changes its ctime and no process path).
fn resolve(script: &str, started_us: i64) -> Result<std::path::PathBuf, &'static str> {
    use std::path::Component;
    let mut todo: std::collections::VecDeque<std::ffi::OsString> = std::collections::VecDeque::new();
    todo.extend(Path::new(script).components().map(|c| c.as_os_str().to_os_string()));
    let mut at = std::path::PathBuf::new();
    let mut hops = 0;
    while let Some(part) = todo.pop_front() {
        match Path::new(&part).components().next() {
            Some(Component::RootDir) => at = std::path::PathBuf::from("/"),
            Some(Component::CurDir) | None => {}
            Some(Component::ParentDir) => {
                at.pop();
            }
            Some(Component::Normal(_)) => {
                let next = at.join(&part);
                let meta = std::fs::symlink_metadata(&next).map_err(|_| "version_unknown")?;
                if !meta.file_type().is_symlink() {
                    at = next;
                    continue;
                }
                hops += 1;
                if hops > MAX_HOPS || changed_us(&meta) > started_us {
                    return Err("version_unknown");
                }
                let target = std::fs::read_link(&next).map_err(|_| "version_unknown")?;
                for c in target.components().rev() {
                    todo.push_front(c.as_os_str().to_os_string());
                }
            }
            Some(Component::Prefix(_)) => return Err("version_unknown"),
        }
    }
    Ok(at)
}

impl Installed for OnDisk {
    fn version(&self, script: &str, started_us: i64) -> Result<String, &'static str> {
        let real = resolve(script, started_us)?;
        for dir in real.ancestors().skip(1).take(8) {
            let manifest = dir.join("package.json");
            let Ok(raw) = std::fs::read(&manifest) else { continue };
            let Ok(pkg) = serde_json::from_slice::<serde_json::Value>(&raw) else { continue };
            if pkg["name"] != "@google/gemini-cli" {
                continue;
            }
            // ctime cannot be set back by the installer, unlike the mtime npm stamps on package files.
            let changed = std::fs::metadata(&manifest).map_err(|_| "version_unknown")?;
            return match pkg["version"].as_str() {
                Some(v) if changed_us(&changed) <= started_us => Ok(v.to_string()),
                _ => Err("version_unknown"),
            };
        }
        Err("version_unknown")
    }
}

fn script_of(probe: &dyn Probe, pid: u32) -> Option<String> {
    let got = RefCell::new(None);
    probe.argv1_matches(pid, &|s| {
        *got.borrow_mut() = Some(s.to_string());
        true
    });
    got.into_inner().filter(|s| Path::new(s).is_absolute())
}

/// What a trusted read of the window shows: its text and whether the manifest sees it working or blocked.
pub struct Seen {
    pub text: String,
    pub state: State,
}

/// A fresh screen read of `a` that passed every trust check (the supported version, the same pane and
/// process before and after, foreground, untruncated, at the bottom, inside the deadline), or why not.
pub fn observe(probe: &dyn Probe, screens: &dyn Screens, installed: &dyn Installed, clock: &dyn Fn() -> Instant, a: &Agent) -> Result<Seen, Refusal> {
    if a.provider != Provider::Gemini || a.kind != Kind::Interactive || a.terminal_host != "herdr_tui" {
        return Err(Refusal("not_herdr_gemini"));
    }
    check_version(probe, installed, a)?;
    let read = read_verdict(probe, screens, clock, clock(), a).map_err(Refusal)?;
    Ok(Seen { text: read.text, state: read.verdict.state })
}

/// Whether `a` may be typed into right now, judged from a fresh screen read.
pub fn ready(probe: &dyn Probe, screens: &dyn Screens, installed: &dyn Installed, clock: &dyn Fn() -> Instant, a: &Agent) -> Result<(), Refusal> {
    let seen = observe(probe, screens, installed, clock, a)?;
    match seen.state {
        State::Working => return Err(Refusal("working")),
        State::Blocked => return Err(Refusal("blocked")),
        State::Idle | State::Unknown => {}
    }
    match compose::judge(&seen.text) {
        Compose::Idle => Ok(()),
        Compose::Refused(code) => Err(Refusal(code)),
    }
}

/// Whether the install `a` was started from is a version with a recorded screen layout, or why not.
fn check_version(probe: &dyn Probe, installed: &dyn Installed, a: &Agent) -> Result<(), Refusal> {
    let script = script_of(probe, a.pid).ok_or(Refusal("version_unknown"))?;
    let version = installed.version(&script, a.process_start_us).map_err(Refusal)?;
    if SUPPORTED.contains(&version.as_str()) {
        Ok(())
    } else {
        Err(Refusal("version_unsupported"))
    }
}

/// Whether the install `a` was started from is a version with a recorded screen layout.
pub fn version_supported(probe: &dyn Probe, installed: &dyn Installed, a: &Agent) -> bool {
    check_version(probe, installed, a).is_ok()
}
