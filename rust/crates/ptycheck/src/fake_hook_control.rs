//! The control side of the stand-in Claude Code for `tally-ptycheck claude-identity`: it runs the SessionStart
//! hook handlers found in its own `--settings` (and nothing else), with whatever input a case hands it.
//! It never tells the supervisor anything itself and never writes an adoption: the real `tally
//! claude-session-hook` is the only thing that reports, from a process that stands below this one.
//!
//! `FAKE_CTL=1` starts a poller on `$FAKE_READY/hookin/`: each `<name>.json` there (taken in name order,
//! once) is the raw hook input. Its suffix says how it is run:
//! - `<name>.json`: as Claude Code runs a hook (`/bin/sh -c <command>`, input on stdin);
//! - `<name>.deepN.json`: N extra `sh` between this process and the reporter (a nested wrapper);
//! - `<name>.oldnonce.json` / `<name>.oldsock.json`: with the spawn word / socket of the FIRST spawn of this rig
//!   (a report of an older generation);
//! - `<name>.sl.json`: given to `tally statusline` instead (the status line channel).
//! `<name>.rc` then holds the handler's exit code, or `none` when no handler was run.
//! `FAKE_CTL_A=<config home>` makes the child of that home start quiet (no file, no report of its own) when
//! it is told which conversation to resume.
//! Hooks that Claude Code would not run are not run here either: `disableAllHooks` in the `--settings`
//! value, the user's `settings.json`, the project's `.claude/settings*.json`, and `allowManagedHooksOnly` in
//! the file `$FAKE_MANAGED_SETTINGS` names (what a managed policy would say).

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn events(line: &str) {
    if let Ok(path) = std::env::var("FAKE_EVENTS") {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{line}");
        }
    }
}

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn setting_off(path: &Path, key: &str) -> bool {
    std::fs::read_to_string(path).ok().and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok()).is_some_and(|v| v[key] == true)
}

/// Why no hook runs, when none does.
fn disabled_by(args: &[String], cwd: &Path, config: &Path) -> Option<&'static str> {
    if inline_settings(args).is_some_and(|v| v["disableAllHooks"] == true) {
        return Some("cli");
    }
    if setting_off(&config.join("settings.json"), "disableAllHooks") {
        return Some("user");
    }
    if ["settings.local.json", "settings.json"].iter().any(|n| setting_off(&cwd.join(".claude").join(n), "disableAllHooks")) {
        return Some("project");
    }
    if std::env::var("FAKE_MANAGED_SETTINGS").is_ok_and(|p| setting_off(Path::new(&p), "allowManagedHooksOnly")) {
        return Some("managed");
    }
    None
}

fn inline_settings(args: &[String]) -> Option<serde_json::Value> {
    let text = args.iter().enumerate().find_map(|(i, a)| match a.strip_prefix("--settings=") {
        Some(v) => Some(v.to_string()),
        None if a == "--settings" => args.get(i + 1).cloned(),
        None => None,
    })?;
    serde_json::from_str(&text).ok()
}

/// The SessionStart handler commands of this process's own `--settings` argument.
fn handlers(args: &[String]) -> Vec<String> {
    let v = inline_settings(args).unwrap_or_default();
    v["hooks"]["SessionStart"].as_array().into_iter().flatten().flat_map(|g| g["hooks"].as_array().into_iter().flatten()).filter_map(|h| h["command"].as_str().map(String::from)).collect()
}

/// `n` shells that stay alive around `command`, so the reporter stands n steps below this process.
fn wrapped(command: &str, n: usize) -> String {
    (0..n).fold(command.to_string(), |inner, _| format!("/bin/sh -c {}; exit $?", quote(&inner)))
}

/// Runs every SessionStart handler with `input` on stdin, as Claude Code does, and waits for each.
/// The exit codes, or None when hooks are off for this process.
pub(crate) fn run_handlers(args: &[String], cwd: &Path, config: &Path, input: &[u8], deep: usize, env: &[(&str, String)]) -> Option<Vec<i32>> {
    if let Some(by) = disabled_by(args, cwd, config) {
        events(&format!("session-start-hook disabled by={by}"));
        return None;
    }
    let mut codes = vec![];
    for command in handlers(args) {
        let mut c = Command::new("/bin/sh");
        c.arg("-c").arg(wrapped(&command, deep)).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
        for (k, v) in env {
            c.env(k, v);
        }
        let Ok(mut child) = c.spawn() else { continue };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(input);
        }
        codes.push(child.wait().ok().and_then(|s| s.code()).unwrap_or(-1));
    }
    Some(codes)
}

/// The first spawn's word and socket, kept for the cases that report as an older generation.
pub(crate) fn remember_generation(ready: &Path) {
    for (var, file) in [("TALLY_CLAUDE_LAUNCH_NONCE", "gen1-nonce"), ("TALLY_CLAUDE_HOOK_SOCKET", "gen1-socket")] {
        if let (Ok(v), false) = (std::env::var(var), ready.join(file).exists()) {
            let _ = std::fs::write(ready.join(file), v);
        }
    }
}

fn run_one(path: &Path, args: &[String], cwd: &Path, config: &Path, ready: &Path) {
    let name = path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let input = std::fs::read(path).unwrap_or_default();
    let stem = name.trim_end_matches(".json");
    let mut env: Vec<(&str, String)> = vec![];
    let old = |f: &str| std::fs::read_to_string(ready.join(f)).unwrap_or_default();
    if stem.ends_with(".oldnonce") {
        env.push(("TALLY_CLAUDE_LAUNCH_NONCE", old("gen1-nonce")));
    }
    if stem.ends_with(".oldsock") {
        env.push(("TALLY_CLAUDE_HOOK_SOCKET", old("gen1-socket")));
    }
    let deep = stem.rsplit_once(".deep").and_then(|(_, n)| n.parse::<usize>().ok()).unwrap_or(0);
    let rc = if stem.ends_with(".sl") {
        let mut c = Command::new("tally").arg("statusline").stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        match c.as_mut() {
            Ok(child) => {
                if let Some(mut stdin) = child.stdin.take() {
                    let _ = stdin.write_all(&input);
                }
                format!("{}", child.wait().ok().and_then(|s| s.code()).unwrap_or(-1))
            }
            Err(_) => "none".to_string(),
        }
    } else {
        match run_handlers(args, cwd, config, &input, deep, &env) {
            Some(codes) if !codes.is_empty() => codes.iter().map(i32::to_string).collect::<Vec<_>>().join(","),
            _ => "none".to_string(),
        }
    };
    events(&format!("hook-ctl {name} rc={rc}"));
    let _ = std::fs::write(path.with_extension("rc"), &rc);
}

/// Polls `$FAKE_READY/hookin/` for inputs to run, in name order, each once.
pub(crate) fn start_poller(args: Vec<String>, cwd: PathBuf, config: PathBuf) {
    let Ok(ready) = std::env::var("FAKE_READY").map(PathBuf::from) else { return };
    remember_generation(&ready);
    std::thread::spawn(move || {
        let dir = ready.join("hookin");
        let _ = std::fs::create_dir_all(&dir);
        loop {
            let mut todo: Vec<PathBuf> = std::fs::read_dir(&dir).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|x| x == "json") && !p.with_extension("rc").exists()).collect();
            todo.sort();
            if let Some(p) = todo.first() {
                // claimed before it runs, so a second poller (an older child still alive) does not run it again
                if std::fs::OpenOptions::new().write(true).create_new(true).open(p.with_extension("rc")).is_ok() {
                    run_one(p, &args, &cwd, &config, &ready);
                }
                continue;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    });
}

/// Whether this child starts quiet: it is the control window's own account and is told which conversation
/// (or the menu, or the latest one) to open, so it writes and reports nothing until a case says so.
pub(crate) fn quiet_start(config: &Path, args: &[String]) -> bool {
    std::env::var("FAKE_CTL_A").is_ok_and(|a| Path::new(&a) == config)
        && args.iter().any(|a| a == "--resume" || a.starts_with("--resume=") || a == "--continue" || a == "-c" || a == "--fork-session")
}
