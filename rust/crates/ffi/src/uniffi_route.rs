//! UniFFI surface of the entry routing (rust/crates/sys/src/route.rs): `tally`'s own arguments decide
//! whether the CLI answers before any setup (a usage, the root help, the skill manual), and what the
//! usage text of a path is. Swift keeps the usage strings and says them.
use tally_sys::route::{entry_route as route, root_route, usage_section, EntryRoute, HelpEntry, RootRoute, SKILL_MANUAL};

/// One `--help` gate registration: its path words and whether only `<path> --help` asks.
#[derive(uniffi::Record)]
pub struct FfiHelpEntry {
    pub path: Vec<String>,
    pub leading: bool,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiEntryRoute {
    /// Print the usage of `entries[index]`, exit 0.
    Usage { index: u32 },
    Help,
    Skill,
    Dispatch,
}

/// What the arguments after the program name ask for before any setup.
#[uniffi::export]
pub fn entry_route(args: Vec<String>, entries: Vec<FfiHelpEntry>) -> FfiEntryRoute {
    let entries: Vec<HelpEntry> = entries.into_iter().map(|e| HelpEntry { path: e.path, leading: e.leading }).collect();
    match route(&args, &entries) {
        EntryRoute::Usage(index) => FfiEntryRoute::Usage { index: index as u32 },
        EntryRoute::Help => FfiEntryRoute::Help,
        EntryRoute::Skill => FfiEntryRoute::Skill,
        EntryRoute::Dispatch => FfiEntryRoute::Dispatch,
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRootRoute {
    Help,
    Skill,
    Dispatch,
}

/// What the arguments after the program name ask for at the root, once no usage was asked for.
#[uniffi::export]
pub fn entry_root_route(args: Vec<String>) -> FfiRootRoute {
    match root_route(&args) {
        RootRoute::Help => FfiRootRoute::Help,
        RootRoute::Skill => FfiRootRoute::Skill,
        RootRoute::Dispatch => FfiRootRoute::Dispatch,
    }
}

/// The part of the root usage `text` that describes `path`.
#[uniffi::export]
pub fn entry_usage_section(path: Vec<String>, text: String) -> String {
    usage_section(&path, &text)
}

/// The text `tally --skill` prints.
#[uniffi::export]
pub fn entry_skill_manual() -> String {
    SKILL_MANUAL.to_string()
}

/// Whether the program a registered hook command starts can run (rust/crates/sys/src/hook_entry.rs);
/// a bare word is looked up in the PATH this process has.
#[uniffi::export]
pub fn hook_entry_runnable(command: String) -> bool {
    tally_sys::hook_entry::hook_entry_runnable(&command, &std::env::var("PATH").unwrap_or_default())
}

/// `ok`, `missing`, `not-regular-file`, `not-executable` or `unparsed` for the program a Claude hook
/// command (after `marker`) starts.
#[uniffi::export]
pub fn harness_command_health(command: String, marker: String) -> String {
    tally_sys::hook_entry::harness_command_health(&command, &marker).to_string()
}

#[derive(uniffi::Record)]
pub struct FfiEntryHealth {
    pub ok: bool,
    pub executables: Vec<String>,
    pub broken: u32,
    pub problem: Option<String>,
}

/// Whether every registration starts a runnable helper, and the first failure found.
#[uniffi::export]
pub fn harness_entry_health(commands: Vec<String>, marker: String) -> FfiEntryHealth {
    let h = tally_sys::hook_entry::harness_entry_health(&commands, &marker);
    FfiEntryHealth { ok: h.ok, executables: h.executables, broken: h.broken as u32, problem: h.problem.map(String::from) }
}

/// The canonical path when `path` is a runnable helper.
#[uniffi::export]
pub fn harness_validate_executable(path: String) -> Option<String> {
    tally_sys::hook_entry::harness_validate(&path)
}

#[derive(uniffi::Enum)]
pub enum FfiHookDisposition {
    Deny { reason: String },
    Prompt { reason: String },
}

/// The caller binds the provider and the opportunity for native interaction.
#[uniffi::export]
pub fn harness_approval(provider: String, decision: String, reason: String, interactive: bool, bash: Option<String>) -> FfiHookDisposition {
    use tally_session_send::approval::{Adapter, Outcome};
    match Adapter::for_provider(&provider).route(&decision, &reason, interactive, bash.as_deref()) {
        Outcome::Deny(reason) => FfiHookDisposition::Deny { reason },
        Outcome::Prompt(reason) => FfiHookDisposition::Prompt { reason },
    }
}

/// The helper a hook registration names, from this process's own binary (the stable entry when inside the app bundle).
#[uniffi::export]
pub fn harness_choose_executable(raw: String) -> Option<String> {
    tally_sys::hook_entry::choose_harness_executable(&raw)
}
