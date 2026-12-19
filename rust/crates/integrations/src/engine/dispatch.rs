//! One item to the per-file operation of its kind, and the closing of the two old receipts that
//! have their own file (Codex hooks, Harness tools). Every operation reports what it found; this
//! module only translates that into the state the engine writes down.
use super::Options;
use crate::ops::owned_files::{remove_outcome, OpError, Outcome};
use crate::ops::settings_hooks::{self, HookSpec};
use crate::ops::{claude_state, cli_link, codex_hooks, completion, harness_io, harness_tools, prompt_commands};
use crate::ops::{shim_zshenv, skill_files, status_line};
use crate::json::scan::parse_foundation;
use crate::receipt::schema::{Item, Kind, State};
use crate::receipt::Env;
use harness_tools::engine::Tools;
use std::fmt::Debug;
use std::path::Path;

/// The command a status line registration of ours starts with.
const STATUS_LINE_COMMAND: &str = "/usr/local/bin/tally statusline claude";

pub(super) enum Done {
    Removed,
    Absent,
    KeptForeign,
    /// Not finished and not failed: the item stays owed (the `.zshenv` block while a shim is left).
    Waiting,
    Failed { kind: String, message: String },
}

fn failed(kind: &str, message: impl Debug) -> Done {
    Done::Failed { kind: kind.to_string(), message: format!("{message:?}") }
}

fn op_failed(e: &OpError) -> Done {
    Done::Failed { kind: format!("{:?}", e.kind), message: format!("{e:?}") }
}

fn done<E: Debug>(outcome: Outcome<E>) -> Done {
    match outcome {
        Outcome::Removed => Done::Removed,
        Outcome::Absent => Done::Absent,
        Outcome::KeptForeign => Done::KeptForeign,
        Outcome::Failed(e) => failed("op", e),
    }
}

/// Several files stand for one item (a skill and the folders it has left, a command and its former
/// names): a failure anywhere is the item's failure, else something removed, else something kept.
fn combine(parts: Vec<Outcome<OpError>>) -> Done {
    if let Some(Outcome::Failed(e)) = parts.iter().find(|p| matches!(p, Outcome::Failed(_))) {
        return op_failed(e);
    }
    let any = |f: fn(&Outcome<OpError>) -> bool| parts.iter().any(f);
    if any(|p| matches!(p, Outcome::Removed)) {
        Done::Removed
    } else if any(|p| matches!(p, Outcome::KeptForeign)) {
        Done::KeptForeign
    } else {
        Done::Absent
    }
}

/// Whether the JSON file at `path` has `keys` (an object path) in it, to tell "nothing of ours"
/// from "somebody else's entry in our slot" when an edit changed nothing.
fn holds(path: &Path, keys: &[&str]) -> bool {
    let Ok(bytes) = std::fs::read(path) else { return false };
    let Some(mut at) = parse_foundation(&bytes) else { return false };
    for k in keys {
        match at.get(k) {
            Some(next) => at = next.clone(),
            None => return false,
        }
    }
    true
}

fn edited<E: Debug>(changed: Result<bool, E>, foreign: impl Fn() -> bool) -> Done {
    match changed {
        Ok(true) => Done::Removed,
        Ok(false) if foreign() => Done::KeptForeign,
        Ok(false) => Done::Absent,
        Err(e) => failed("edit", e),
    }
}

fn hook_spec(component: &str) -> Option<HookSpec<'static>> {
    Some(match component {
        "claudeNotificationHook" => HookSpec::Notification,
        "claudeAgentHooks" => HookSpec::Agent,
        "claudeKnockHooks" => HookSpec::Knock,
        "claudeArtifactHook" => HookSpec::ArtifactRetired,
        _ => return None,
    })
}

pub(super) fn harness_root(env: &Env) -> String {
    env.tally_dir.join("harness").to_string_lossy().into_owned()
}

/// The two old-receipt sessions a batch may need, taken once (the engine's own lock is the outer
/// one; neither of these waits). A lock or receipt that cannot be had is the reason its items fail.
pub(super) struct Legacy<'a> {
    pub codex: Option<Result<codex_hooks::Lock, String>>,
    pub tools: Option<Result<Tools<'a>, String>>,
}

pub(super) fn codex_session(env: &Env, wanted: bool) -> Option<Result<codex_hooks::Lock, String>> {
    wanted.then(|| codex_hooks::lock(&env.tally_dir, false).map_err(|e| format!("{e:?}")))
}

pub(super) fn tools_session<'a>(lock: &'a Option<Result<harness_io::Lock, String>>, root: &str)
    -> Option<Result<Tools<'a>, String>> {
    let lock = match lock.as_ref()? {
        Ok(l) => l,
        Err(e) => return Some(Err(e.clone())),
    };
    Some(match Tools::open(lock, root) {
        Ok(Some(tools)) => tools.begin().map(|()| tools).map_err(|e| format!("{e:?}")),
        Ok(None) => Err("the old Harness tools receipt is gone".to_string()),
        Err(e) => Err(format!("{e:?}")),
    })
}

pub(super) fn harness_lock(root: &str, wanted: bool) -> Option<Result<harness_io::Lock, String>> {
    wanted.then(|| harness_io::lock(root).map_err(|e| format!("{e:?}")))
}

pub(super) struct Dispatcher<'a, 'b> {
    pub env: &'a Env,
    pub opts: &'a Options<'a>,
    pub legacy: &'a Legacy<'b>,
}

impl Dispatcher<'_, '_> {
    pub fn run(&self, item: &Item) -> Done {
        let target = Path::new(&item.target);
        match item.kind {
            Kind::SettingsHook => match hook_spec(&item.component) {
                Some(spec) => edited(settings_hooks::remove(target, spec), || false),
                None if prompt_hook(&item.component) => edited(settings_hooks::remove_prompt_every_name(target), || false),
                None => failed("spec", format!("no hook is known for component {}", item.component)),
            },
            Kind::StatusLine => {
                let command = item.spec.get("command").and_then(|c| c.as_str()).unwrap_or(STATUS_LINE_COMMAND);
                edited(status_line::remove(target, command), || holds(target, &["statusLine"]))
            }
            Kind::McpServer => {
                edited(claude_state::remove_mcp_server(target), || holds(target, &["mcpServers", "tally"]))
            }
            Kind::CodexHooks => self.codex(item, target),
            Kind::HarnessFile => match &self.legacy.tools {
                Some(Ok(tools)) => done(tools.remove_path(&item.target)),
                Some(Err(e)) => failed("legacy-receipt", e),
                None => failed("legacy-receipt", "no Harness session"),
            },
            Kind::SkillFile => {
                let files = std::iter::once(target.to_path_buf()).chain(skill_files::former_files(target));
                combine(files.map(|f| remove_outcome(&f, skill_files::is_ours, true)).collect())
            }
            Kind::PromptCommand => {
                let names: Vec<String> = item.spec.get("formerNames").and_then(|n| n.as_array()).into_iter().flatten()
                    .filter_map(|n| n.as_str().map(str::to_string)).collect();
                let names: Vec<&str> = names.iter().map(String::as_str).collect();
                let files = prompt_commands::removal_targets(target, &names);
                combine(files.iter().map(|f| remove_outcome(f, prompt_commands::is_ours, true)).collect())
            }
            Kind::CompletionFile => done(remove_outcome(target, completion::is_ours, false)),
            Kind::CliSymlink => done(cli_link::remove_outcome(target, self.opts.points_at_ours)),
            Kind::ShimScript => done(shim_zshenv::remove_script_outcome(target)),
            Kind::ZshenvBlock => match shim_zshenv::strip_block_outcome(&self.env.tally_dir.join("bin"), target) {
                // A shim still there: the block is not done, and "kept" would stop anyone retrying it.
                Outcome::KeptForeign => Done::Waiting,
                other => done(other),
            },
            Kind::SharedLink | Kind::UnknownLegacy => failed("kind", "this kind is never executed"),
        }
    }

    fn codex(&self, item: &Item, target: &Path) -> Done {
        let Some(command) = item.spec.get("command").and_then(|c| c.as_str()) else {
            return failed("spec", "a Codex hooks item without its command");
        };
        match &self.legacy.codex {
            Some(Ok(lock)) => done(codex_hooks::remove_path(lock, target, command)),
            Some(Err(e)) => failed("legacy-lock", e),
            None => failed("legacy-lock", "no Codex session"),
        }
    }
}

fn prompt_hook(component: &str) -> bool {
    ["claudeTallyHook", "claudeModelHook", "claudeSwitchHook"].contains(&component)
}

/// What the old receipt's closing needs to know about an item, read off the state the engine wrote.
fn recorded<E>(state: State, failure: impl Fn() -> E) -> Option<Outcome<E>> {
    match state {
        State::Removed => Some(Outcome::Removed),
        State::Absent => Some(Outcome::Absent),
        State::KeptForeign => Some(Outcome::KeptForeign),
        State::Failed => Some(Outcome::Failed(failure())),
        State::Installed | State::Removing => None,
    }
}

/// Retires the old Codex receipt once every path in it is settled in the unified receipt.
pub(super) fn retire_codex(lock: &codex_hooks::Lock, env: &Env, items: &[Item]) -> Result<bool, String> {
    let owned: Vec<(&str, Outcome<codex_hooks::Error>)> = items.iter().filter(|i| i.kind == Kind::CodexHooks)
        .filter_map(|i| Some((i.target.as_str(), recorded(i.state, || codex_hooks::Error::Foundation)?))).collect();
    let results: Vec<(&str, &Outcome<codex_hooks::Error>)> = owned.iter().map(|(p, o)| (*p, o)).collect();
    codex_hooks::settle(lock, &env.tally_dir, &results).map_err(|e| format!("{e:?}"))
}

/// Archives and drops the old Harness tools receipt once every file in it is settled.
pub(super) fn retire_tools(tools: &Tools<'_>, batch: &str, items: &[Item]) -> Result<bool, String> {
    let owned: Vec<(&str, Outcome<harness_tools::Error>)> = items.iter().filter(|i| i.kind == Kind::HarnessFile)
        .filter_map(|i| Some((i.target.as_str(), recorded(i.state, || harness_tools::Error::InvalidToolsReceipt)?))).collect();
    let results: Vec<(&str, &Outcome<harness_tools::Error>)> = owned.iter().map(|(p, o)| (*p, o)).collect();
    tools.finish(batch, &results).map_err(|e| format!("{e:?}"))
}
