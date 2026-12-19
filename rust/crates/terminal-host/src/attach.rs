//! What `tally attach` does once the address has named one window: refuse, or the argv to exec.

use crate::binding::{self, Binding, Verdict};
use crate::herdr_core;
use crate::host::{self, HostKind};
use crate::tmux;
use std::path::Path;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Refusal {
    /// The window has no host this crate can reconnect to (an ordinary terminal, herdr, or one that
    /// could not be identified).
    UnsupportedHost,
    /// It had one and it is gone or replaced.
    StaleTarget,
}

impl Refusal {
    pub fn name(self) -> &'static str {
        match self {
            Refusal::UnsupportedHost => "unsupported_host",
            Refusal::StaleTarget => "stale_target",
        }
    }

    /// Distinct from 3 (not found) and 8 (ambiguous); 4 and 7 are what a stale and an unsupported
    /// send have always ended with.
    pub fn exit_code(self) -> i32 {
        match self {
            Refusal::StaleTarget => 4,
            Refusal::UnsupportedHost => 7,
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Plan {
    Exec(Vec<String>),
    /// A herdr Core window: Tally's own viewer reconnects it (`viewer::attach`), nothing is exec'd.
    HerdrCore,
    Refused(Refusal, String),
}

/// The caller knows the address, this crate does not; it must never print a bare tmux command,
/// which would skip the identity guard.
pub const ADDRESS_PLACEHOLDER: &str = "<address>";

fn refused(kind: Refusal, why: &str) -> Plan {
    Plan::Refused(kind, format!("{}: {why}", kind.name()))
}

/// Decide from the binding on disk and the server's answer right now. `current_tmux` is `$TMUX` of
/// the process running `tally attach`, which decides between attaching and switching a client.
pub fn plan(state_dir: &Path, supervisor_pid: u32, supervisor_start: &str, current_tmux: Option<&str>) -> Plan {
    plan_with(state_dir, supervisor_pid, supervisor_start, current_tmux, &herdr_core::REAL)
}

pub fn plan_with(state_dir: &Path, supervisor_pid: u32, supervisor_start: &str, current_tmux: Option<&str>, world: &herdr_core::World) -> Plan {
    let Some(b) = binding::read(state_dir, supervisor_pid, supervisor_start) else {
        if let Some(n) = host::native_read(state_dir, supervisor_pid, supervisor_start) {
            if n.core_bound() {
                return Plan::HerdrCore;
            }
            // A herdr TUI pane is only asked about (read-only): the answer names where the window is NOW.
            if let Some(pane) = (n.kind == HostKind::HerdrTui).then(|| host::tui_pane(&n, supervisor_pid, world)).flatten() {
                return refused(Refusal::UnsupportedHost, &host::tui_refusal(&pane));
            }
            return refused(Refusal::UnsupportedHost, &host::native_refusal(&n));
        }
        return refused(
            Refusal::UnsupportedHost,
            "this window runs in an ordinary terminal, which tally cannot reconnect to; \
             start windows you want to close with `tally claude --keep-running`",
        );
    };
    let Some(tmux_bin) = tmux::find() else {
        return refused(Refusal::StaleTarget, "tmux is not installed on this Mac");
    };
    let live = match tmux::probe(Path::new(&b.socket), &b.pane_id) {
        Ok(live) => live,
        Err(why) => return refused(Refusal::StaleTarget, &format!("the tmux server that held this window is gone ({why})")),
    };
    if let Verdict::Stale(why) = binding::verify(&b, &live) {
        return refused(Refusal::StaleTarget, why);
    }
    argv(&tmux_bin, &b, current_tmux)
}

/// The condition tmux evaluates itself, in the same command that attaches: the server, its start
/// time, the pane's process and its terminal device must be what was published. The check above
/// leaves a gap between asking and exec; this one has none, because `if-shell -F` and the attach
/// it guards run in one server command queue. `None` when a value is not plain (it goes into a
/// tmux format, where a comma or brace would change what is compared).
fn guard(b: &Binding) -> Option<String> {
    let mut clauses = vec![
        ("pid", b.server_pid.to_string()),
        ("start_time", b.server_start.clone()),
        ("pane_pid", b.pane_pid.to_string()),
        // `remain-on-exit` keeps an ended pane's pid and tty; the first check refuses it, so must this.
        ("pane_dead", "0".into()),
    ];
    clauses.extend(b.pane_tty.iter().map(|t| ("pane_tty", t.clone())));
    let plain = |v: &str| !v.is_empty() && v.chars().all(|c| c.is_ascii_alphanumeric() || "/._-".contains(c));
    if !clauses.iter().all(|(_, v)| plain(v)) {
        return None;
    }
    clauses.iter().rev().map(|(k, v)| format!("#{{==:#{{{k}}},{v}}}")).reduce(|acc, c| format!("#{{&&:{c},{acc}}}"))
}

/// What a failed guard runs: print the reason, then fail with a read-only command that always errors
/// (a built-in option name cannot be created by the user; a session name or `@` option could be).
const REFUSED: &str = "display-message -p stale_target ; show-options -gv __tally_refused__";

fn argv(tmux_bin: &Path, b: &Binding, current_tmux: Option<&str>) -> Plan {
    // `$TMUX` is `<socket>,<server pid>,<session index>`: inside this very server, switch instead.
    let ours = |current: &str| {
        current.split(',').next().and_then(|s| std::fs::canonicalize(s).ok()).as_deref() == Some(Path::new(&b.socket))
    };
    let verb = match current_tmux.filter(|c| !c.is_empty()) {
        None => "attach-session",
        Some(current) if ours(current) => "switch-client",
        Some(_) => {
            return refused(
                Refusal::UnsupportedHost,
                &format!(
                    "you are inside another tmux server; run this in a new terminal window instead: tally attach {ADDRESS_PLACEHOLDER}"
                ),
            )
        }
    };
    let Some(cond) = guard(b) else { return refused(Refusal::StaleTarget, "the published host has a value tally cannot check") };
    // The target is always the pane id: a name or an index can name a neighbour.
    let tmux = tmux_bin.to_string_lossy().into_owned();
    // `-u`: tmux treats a client without a UTF-8 locale (an ssh with no LANG) as ASCII only and draws every wide character as `_`.
    Plan::Exec(vec![
        tmux, "-u".into(), "-S".into(), b.socket.clone(), "if-shell".into(), "-F".into(), "-t".into(), b.pane_id.clone(),
        cond, format!("{verb} -t {}", b.pane_id), REFUSED.into(),
    ])
}
