//! The settings a supervisor adds to ONE spawn of Claude Code so its SessionStart hook reports the
//! conversation. Measured on Claude Code 2.1.348 (`tally-ptycheck claude-settings-matrix`): hooks of
//! every layer run (user, project, local, `--settings`), a second `--settings` REPLACES the first
//! instead of merging with it, and `--settings` with `disableAllHooks` turns every hook off. So the
//! rules are: no `--settings` means one is added; one inline JSON means the group is inserted into
//! it; everything else is passed through untouched and the window simply has no extra evidence.

use super::json_insert::{add_session_start_group, Refusal};
use crate::launch::shell_quote;
use crate::start_mode::settings_flags;
use serde_json::{json, Value};

#[derive(Debug, PartialEq, Eq)]
pub enum Skip {
    /// `--settings <path>`: reading the file into argv could expose what it holds; passed through.
    PathForm,
    /// Two or more `--settings`: the last one wins, so adding a third would hide the user's.
    Multiple,
    /// `--settings` with no value.
    MissingValue,
    /// The inline text is not strict JSON, repeats a key, or holds a type the group cannot join.
    Unsafe(Refusal),
    /// `disableAllHooks` is true: the user turned hooks off and we do not argue.
    HooksDisabled,
    /// The same handler is already there.
    AlreadyThere,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Injection {
    /// The arguments to spawn with.
    Injected(Vec<String>),
    /// The arguments are spawned as they are.
    Skipped(Skip),
}

/// The command a hook runs: this exact executable, never found through PATH (a shim there may
/// rewrite it), replaced by `exec` so no shell stands between Claude Code and the reporter.
pub fn hook_command(exe: &str) -> String {
    format!("exec {} claude-session-hook", shell_quote(exe))
}

fn group(command: &str) -> Value {
    json!({"hooks": [{"type": "command", "command": command, "timeout": 3}]})
}

fn has_handler(v: &Value, command: &str) -> bool {
    v["hooks"]["SessionStart"].as_array().is_some_and(|groups| {
        groups.iter().any(|g| g["hooks"].as_array().is_some_and(|hs| hs.iter().any(|h| h["command"].as_str() == Some(command))))
    })
}

/// `args` as they should be spawned. The caller keeps its own copy: nothing here is written back
/// into the launch intent, so a relaunch builds its settings again from the original words.
pub fn inject(args: &[String], command: &str) -> Injection {
    let flags = settings_flags(args);
    let group_text = group(command).to_string();
    let skip = |s| Injection::Skipped(s);
    match flags.as_slice() {
        [] => {
            let value = json!({"hooks": {"SessionStart": [group(command)]}}).to_string();
            // Up front: nothing before it can be a flag waiting for a value, and it stays ahead of any bare `--`.
            Injection::Injected(["--settings".to_string(), value].into_iter().chain(args.iter().cloned()).collect())
        }
        [one] => {
            let Some(text) = one.value.as_deref() else { return skip(Skip::MissingValue) };
            if !text.trim_start().starts_with('{') {
                return skip(Skip::PathForm);
            }
            let Ok(parsed) = serde_json::from_str::<Value>(text) else { return skip(Skip::Unsafe(Refusal::NotJson)) };
            match parsed.get("disableAllHooks") {
                Some(Value::Bool(true)) => return skip(Skip::HooksDisabled),
                Some(Value::Bool(false)) | None => {}
                Some(_) => return skip(Skip::Unsafe(Refusal::WrongType)),
            }
            if has_handler(&parsed, command) {
                return skip(Skip::AlreadyThere);
            }
            match add_session_start_group(text, &group_text) {
                Ok(new_text) => {
                    let word = if one.joined { format!("--settings={new_text}") } else { new_text };
                    let mut out = args[..one.range.start].to_vec();
                    if !one.joined {
                        out.push("--settings".into());
                    }
                    out.push(word);
                    out.extend_from_slice(&args[one.range.end..]);
                    Injection::Injected(out)
                }
                Err(r) => skip(Skip::Unsafe(r)),
            }
        }
        _ => skip(Skip::Multiple),
    }
}
