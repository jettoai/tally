//! tmux consumes the agent's OSC 7501. Mirror the supervisor's state only to
//! the Herdr terminal running this attach. The guarded backend owns all input.
use serde_json::Value;
use std::{
    ffi::OsString,
    fs,
    io::{self, IsTerminal, Write},
    os::unix::process::ExitStatusExt,
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant},
};
use tally_session_send::{address, registry};
use tally_terminal_host::{
    binding::{self, Binding},
    proc_tty::start_text,
    tmux,
};

fn lookup(dir: &Path, target: &str) -> Option<Binding> {
    let mut matches = fs::read_dir(dir).ok()?.flatten().filter_map(|entry| {
        let name = entry.file_name();
        let pid = name
            .to_str()?
            .strip_suffix(registry::SUFFIX)?
            .parse()
            .ok()?;
        let start = start_text(pid)?;
        let r = registry::read(dir, pid, &start)?;
        (r.address == target).then_some((pid, start))
    });
    let (pid, start) = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    binding::read(dir, pid, &start)
}

// Never copy free text, titles, IDs or command output into a terminal control sequence.
fn report(provider: &str, child: u32, state: &Value) -> Option<String> {
    if state["childPid"].as_u64()? != u64::from(child) {
        return None;
    }
    let app = match provider {
        "claude" => "claude-code",
        "codex" => "codex",
        _ => return None,
    };
    let (status, kind) = match state["state"].as_str()? {
        "working" => ("working", ""),
        "idle" => ("idle", ""),
        "blocked" => (
            "blocked",
            match state["noticeType"].as_str() {
                Some("permission_prompt") => ":kind=permission",
                _ => ":kind=question",
            },
        ),
        _ => return None,
    };
    Some(format!("\x1b]7501;state={status}:app={app}{kind}\x1b\\"))
}

fn current(dir: &Path, b: &Binding, target: &str) -> Option<String> {
    let pid = b.supervisor_pid;
    let start = start_text(pid)?;
    if start != b.supervisor_start || binding::read(dir, pid, &start)? != *b {
        return None;
    }
    let r = registry::read(dir, pid, &start)?;
    let child = r.child_pid?;
    if r.address != target || start_text(child)? != r.child_start? {
        return None;
    }
    let bytes = fs::read(dir.join(format!("{pid}.state"))).ok()?;
    report(&r.provider, child, &serde_json::from_slice(&bytes).ok()?)
}

#[derive(Default)]
struct Display(Option<String>);

impl Display {
    fn update(&mut self, out: &mut impl Write, next: Option<String>) -> io::Result<()> {
        if self.0 != next {
            out.write_all(
                next.as_deref()
                    .unwrap_or("\x1b]7501;state=clear\x1b\\")
                    .as_bytes(),
            )?;
            out.flush()?;
            self.0 = next;
        }
        Ok(())
    }
}

pub fn attach(args: &[OsString], command: &mut Command) -> Option<i32> {
    let [verb, arg] = args else { return None };
    if verb != "attach"
        || std::env::var_os("TMUX").is_some()
        || std::env::var_os("HC_TERMINAL_ID")?.is_empty()
        || !io::stdin().is_terminal()
        || !io::stdout().is_terminal()
    {
        return None;
    }
    let target = arg.to_str()?;
    address::parse(target)?;
    let dir = PathBuf::from(std::env::var_os("HOME")?).join(".tally/supervisor-state");
    let b = lookup(&dir, target)?;
    let mut client = command.spawn().ok()?;
    let mut display = Display::default();
    let mut out = io::stdout().lock();
    let mut check = Instant::now();
    let result = loop {
        match client.try_wait() {
            Ok(Some(exit)) => break Ok(exit),
            Err(_) => break client.wait(),
            Ok(None) => {}
        }
        let next = current(&dir, &b, target);
        if Instant::now() >= check || (next != display.0 && display.0.is_some()) {
            let visible =
                next.filter(|_| tmux::pane_clients(&b).is_some_and(|p| p.contains(&client.id())));
            if display.update(&mut out, visible).is_err() {
                break client.wait();
            }
            // Check the active pane periodically even if the provider stays idle.
            check = Instant::now()
                + Duration::from_millis(if display.0.is_some() { 2000 } else { 500 });
        }
        std::thread::sleep(Duration::from_millis(250));
    };
    let _ = display.update(&mut out, None);
    Some(result.map_or(1, |exit| {
        exit.code()
            .unwrap_or_else(|| 128 + exit.signal().unwrap_or(0))
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_report_the_current_supported_child_and_known_states() {
        let mut state = json!({"childPid":29,"state":"working","reason":"\x1b]52;ignored"});
        assert_eq!(
            report("claude", 29, &state).unwrap(),
            "\x1b]7501;state=working:app=claude-code\x1b\\"
        );
        assert!(report("claude", 30, &state).is_none());
        assert!(report("other", 29, &state).is_none());
        state["state"] = json!("blocked");
        state["noticeType"] = json!("permission_prompt");
        assert_eq!(
            report("codex", 29, &state).unwrap(),
            "\x1b]7501;state=blocked:app=codex:kind=permission\x1b\\"
        );
        for value in ["sleeping", "unknown", "working:app=other"] {
            state["state"] = json!(value);
            assert!(report("codex", 29, &state).is_none());
        }
    }

    #[test]
    fn unchanged_status_is_silent_and_detach_clears_only_our_report() {
        let mut display = Display::default();
        let mut out = vec![];
        let idle = report("codex", 42, &json!({"state":"idle","childPid":42}));
        for event in [None, idle.clone(), idle, None, None] {
            display.update(&mut out, event).unwrap();
        }
        assert_eq!(
            out,
            b"\x1b]7501;state=idle:app=codex\x1b\\\x1b]7501;state=clear\x1b\\"
        );
    }
}
