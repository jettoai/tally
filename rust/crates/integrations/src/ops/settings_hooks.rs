//! Port of the settings.json removal surgery: `editSettings` (IntegrationsStore.swift) and the
//! `settingsWithout…Hook` family (IntegrationsAgentHook, IntegrationsKnockHook,
//! IntegrationsNotificationHook, IntegrationsArtifactHook, IntegrationsPromptHook). The Swift
//! functions are the oracle: tests/run-rmparity-tests.sh (settings mode) runs both on the same
//! file tree and compares the trees byte for byte.
//!
//! The rule everywhere: take out our hook, then every container its going left empty (entry,
//! event, `hooks`), and leave whatever the user put beside it exactly as it was.
use super::owned_files::{file_data, json_outstanding};
use crate::json::{layout::render, scan::parse_foundation, value::{key_eq, Json}};
use std::path::Path;

/// The failure classes of plan section 2.5 that settings.json edits can reach.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    /// The file exists but cannot be read or parsed; it is left as it was (Swift code 5).
    Unreadable,
    /// The edited document cannot be written back faithfully (Swift code 7).
    Encoding,
    /// An input shape the Swift behaviour was not measured for; refuse instead of guessing.
    Unsupported,
    Io { errno: i32 },
    /// `removalPass` kept a path that is still owed without any remover having thrown (Swift
    /// `NSError` code 7, the same code as `Encoding`; told apart by its message).
    Incomplete,
}

pub type Edit<'a> = &'a dyn Fn(&Json) -> Result<Option<Json>, ErrorKind>;

/// `editSettings`: read, edit, write back in the file's own layout. Writes the PHYSICAL file, so a
/// shared symlink is never replaced by a regular file. A removal on a missing or empty file has
/// nothing to remove, so (unlike Swift) no fresh document is ever created here.
pub fn edit_settings(file: &Path, edit: Edit) -> Result<bool, ErrorKind> {
    #[cfg(feature = "mutant-symlink")]
    let target = file.to_path_buf();
    #[cfg(not(feature = "mutant-symlink"))]
    let target = std::fs::canonicalize(file).unwrap_or_else(|_| file.to_path_buf());
    // `receiptFileData`: absent only for ENOENT/ENOTDIR; a folder we may not search is not a fresh document.
    let original = file_data(&target).map_err(|_| ErrorKind::Unreadable)?;
    let settings = match original.as_deref() {
        None | Some([]) => Json::Object(vec![]),
        Some(bytes) => match parse_foundation(bytes) {
            Some(value @ Json::Object(_)) => value,
            _ => return Err(ErrorKind::Unreadable),
        },
    };
    let Some(merged) = edit(&settings)? else { return Ok(false) };
    let out = render(&merged, original.as_deref()).map_err(|_| ErrorKind::Encoding)?;
    write_replacing(&target, &out).map_err(|e| ErrorKind::Io { errno: e.raw_os_error().unwrap_or(0) })?;
    Ok(true)
}

/// `Data.write(options: .atomic)`: a temporary file next to the target, the target's permission
/// bits, then a rename over it.
fn write_replacing(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = target.with_file_name(format!(".{name}.tally-tmp-{}", std::process::id()));
    let result = std::fs::write(&tmp, bytes)
        .and_then(|()| std::fs::set_permissions(&tmp, std::fs::metadata(target)?.permissions()))
        .and_then(|()| std::fs::rename(&tmp, target));
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

// MARK: document helpers (a Swift `[String: Any]` as an ordered, key_eq-unique member list)

type Members = Vec<(String, Json)>;

pub(crate) fn with(members: &Members, key: &str, value: Json) -> Members {
    let mut out = members.clone();
    match out.iter_mut().find(|(k, _)| key_eq(k, key)) {
        Some(slot) => slot.1 = value,
        None => out.push((key.to_string(), value)),
    }
    out
}

pub(crate) fn without(members: &Members, key: &str) -> Members {
    members.iter().filter(|(k, _)| !key_eq(k, key)).cloned().collect()
}

/// `as? [[String: Any]]`: an array whose every element is an object.
pub(crate) fn dict_array(value: &Json) -> Option<&[Json]> {
    match value {
        Json::Array(items) if items.iter().all(|i| matches!(i, Json::Object(_))) => Some(items),
        _ => None,
    }
}

fn string_of<'a>(value: Option<&'a Json>) -> Option<&'a str> {
    match value {
        Some(Json::String(s)) => Some(s),
        _ => None,
    }
}

/// `settingsWithout…Hook`: our hook out of `event`'s entries, nil when none was there. `matcher`
/// (prompt hook only) restricts the entries to those carrying exactly that matcher.
fn without_hook(settings: &Json, event: &str, matcher: Option<&str>, ours: &dyn Fn(&Json) -> bool) -> Option<Json> {
    let Json::Object(top) = settings else { return None };
    let Some(Json::Object(hooks)) = settings.get("hooks") else { return None };
    let entries = settings.get("hooks")?.get(event).and_then(dict_array)?;
    let mut kept = Vec::new();
    let mut removed = false;
    for entry in entries {
        let inside = entry.get("hooks").and_then(dict_array).unwrap_or_default();
        let matches_matcher = matcher.is_none_or(|m| string_of(entry.get("matcher")).is_some_and(|e| key_eq(e, m)));
        if !(matches_matcher && inside.iter().any(|h| ours(h))) {
            kept.push(entry.clone());
            continue;
        }
        removed = true;
        #[cfg(feature = "mutant-dropentry")]
        continue;
        #[allow(unreachable_code)]
        let remaining: Vec<Json> = inside.iter().filter(|h| !ours(h)).cloned().collect();
        let (Json::Object(members), false) = (entry, remaining.is_empty()) else { continue };
        kept.push(Json::Object(with(members, "hooks", Json::Array(remaining))));
    }
    if !removed {
        return None;
    }
    let hooks = if kept.is_empty() { without(hooks, event) } else { with(hooks, event, Json::Array(kept)) };
    #[cfg(feature = "mutant-keepempty")]
    return Some(Json::Object(with(top, "hooks", Json::Object(hooks))));
    #[allow(unreachable_code)]
    Some(Json::Object(if hooks.is_empty() { without(top, "hooks") } else { with(top, "hooks", Json::Object(hooks)) }))
}

// MARK: what is ours, per hook family

fn ends_with(marker: String) -> impl Fn(&Json) -> bool {
    move |hook| string_of(hook.get("command")).is_some_and(|c| c.ends_with(&marker))
}

/// `isOurHook` of IntegrationsPromptHook.swift for the one `/tally` command (`tallyPromptCommand`):
/// a tool hook on our MCP server naming a current or former tool, or a command ending in a current
/// or former subcommand (optionally followed by the backstop flag).
fn is_prompt_hook(hook: &Json) -> bool {
    if string_of(hook.get("type")) == Some("mcp_tool") {
        return string_of(hook.get("server")) == Some("tally")
            && ["pick", "pick_account", "pick_model"].contains(&string_of(hook.get("tool")).unwrap_or(""));
    }
    let Some(line) = string_of(hook.get("command")) else { return false };
    let bare = line.strip_suffix(" --backstop").unwrap_or(line);
    ["hook-tally", "hook-switch", "hook-model"].iter().any(|m| bare.ends_with(&format!(" {m}")))
}

/// The matchers `/tally` has answered to, current name first (`promptHookMatchers`).
pub const PROMPT_MATCHERS: [&str; 4] = ["tally", "tally-account", "tally-model", "tally-switch"];
const AGENT_EVENTS: [&str; 3] = ["SubagentStart", "SubagentStop", "Stop"];
const KNOCK_EVENTS: [&str; 4] = ["UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "PreToolUse"];

#[derive(Debug, Clone, Copy)]
pub enum HookSpec<'a> {
    Agent,
    Knock,
    Notification,
    /// The retired Artifact hook (`retireArtifactHook` runs this same removal).
    ArtifactRetired,
    /// One matcher of the `/tally` prompt hook; None is the current name.
    Prompt { matcher: Option<&'a str> },
}

/// One event of a spec: the matcher its entries must carry (prompt hook only) and what is ours in it.
type Target = (&'static str, Option<String>, Box<dyn Fn(&Json) -> bool>);

fn targets(spec: HookSpec) -> Vec<Target> {
    let each = |events: &[&'static str], marker: &dyn Fn(&str) -> String| -> Vec<Target> {
        events.iter().map(|e| (*e, None, Box::new(ends_with(marker(e))) as Box<dyn Fn(&Json) -> bool>)).collect()
    };
    match spec {
        HookSpec::Agent => each(&AGENT_EVENTS, &|e| format!(" hook-agents {e}")),
        HookSpec::Knock => each(&KNOCK_EVENTS, &|e| format!(" hook-knock {e}")),
        HookSpec::Notification => each(&["Notification"], &|_| " hook-notify claude".into()),
        HookSpec::ArtifactRetired => each(&["PreToolUse"], &|_| " hook-artifact".into()),
        HookSpec::Prompt { matcher } => {
            vec![("UserPromptExpansion", Some(matcher.unwrap_or("tally").to_string()), Box::new(is_prompt_hook))]
        }
    }
}

/// `removeAgentHooks(in:)`, `removeKnockHooks(in:)`, `removeNotificationHook(in:)`,
/// `removeArtifactHook(in:)`, `removePromptHook(in:hook:matcher:)`. Multi-event specs attempt every
/// event whatever any other did and report the first failure. Ok(true) when the file changed.
pub fn remove(file: &Path, spec: HookSpec) -> Result<bool, ErrorKind> {
    let (mut changed, mut failure) = (false, None);
    for (event, matcher, ours) in targets(spec) {
        match edit_settings(file, &|s| Ok(without_hook(s, event, matcher.as_deref(), &*ours))) {
            Ok(c) => changed |= c,
            Err(e) => failure = failure.or(Some(e)),
        }
    }
    failure.map_or(Ok(changed), Err)
}

/// `settingsMayCarry…Hook`: the file still owes this removal. It is there and carries ours, or is
/// there and cannot be read or parsed; absent and empty owe nothing. Also the `owes` of the passes.
pub fn may_carry(file: &Path, spec: HookSpec) -> bool {
    json_outstanding(file, |doc| {
        targets(spec).iter().any(|(event, matcher, ours)| without_hook(doc, event, matcher.as_deref(), &**ours).is_some())
    })
}

/// `removePromptHookEveryName`: the current matcher and every former one, all attempted.
pub fn remove_prompt_every_name(file: &Path) -> Result<bool, ErrorKind> {
    let (mut changed, mut failure) = (false, None);
    for matcher in PROMPT_MATCHERS {
        match remove(file, HookSpec::Prompt { matcher: Some(matcher) }) {
            Ok(c) => changed |= c,
            Err(e) => failure = failure.or(Some(e)),
        }
    }
    failure.map_or(Ok(changed), Err)
}
