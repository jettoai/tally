//! Whether the Esc a window would be sent is still Codex's interrupt key, read from what the child was
//! actually launched with and the configuration files Codex layers over it (rust-v0.174.0
//! codex-rs/tui/src/keymap.rs: the key is `tui.keymap.chat.interrupt_turn`, default plain Esc; every
//! remap, unbind or vim-mode change lives under `tui.keymap`).
//!
//! Sources read, each as TOML (a comment or an unrelated string is not a key): the account's
//! `config.toml`, the selected profile's `<home>/<name>.config.toml`, every `.codex/config.toml` from
//! each candidate working directory upwards (the launch directory and the one a `-C` moves to), the
//! system files, and every `-c` override. A file that is absent is the default. A file that exists and
//! cannot be read or parsed, a profile whose name cannot be read off the arguments, and a managed
//! preference that is present but cannot be read here are `Unknown`: the caller refuses the Esc for
//! both `Customized` and `Unknown`, the split only says why.
//!
//! NAMED BLIND SPOT: the cloud enterprise bundle is not readable here. The managed preference is only
//! looked for as a file (`/Library/Managed Preferences/...`); a present one refuses, an absent one is no evidence of a policy.

use super::launch_args::{self, Profile};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Keymap {
    Default,
    Customized,
    Unknown,
}

pub struct KeymapInput<'a> {
    /// The argument vector the child was actually started with.
    pub argv: &'a [String],
    pub home: &'a Path,
    /// Candidate working directories: where the window really is, the checkout root, the launch cwd.
    pub directories: &'a [PathBuf],
    pub system_files: &'a [PathBuf],
    /// Where a macOS managed preference for Codex would live; one that exists cannot be read here.
    pub managed_markers: &'a [PathBuf],
}

/// Whether a parsed TOML tree names the interrupt key or anything under `tui.keymap`.
fn names_keymap(table: &toml::Table, parent: &str) -> bool {
    table.iter().any(|(key, value)| {
        key == "interrupt_turn" || (key == "keymap" && parent == "tui") || names_value(value, key)
    })
}

fn names_value(value: &toml::Value, key: &str) -> bool {
    match value {
        toml::Value::Table(t) => names_keymap(t, key),
        toml::Value::Array(items) => items.iter().any(|v| names_value(v, key)),
        _ => false,
    }
}

/// One file: absent is the default, unreadable or unparsable is unknown.
fn read_file(path: &Path) -> Keymap {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == ErrorKind::NotFound => return Keymap::Default,
        Err(_) => return Keymap::Unknown,
    };
    let Ok(text) = String::from_utf8(bytes) else { return Keymap::Unknown };
    match text.parse::<toml::Table>() {
        Ok(table) if names_keymap(&table, "") => Keymap::Customized,
        Ok(_) => Keymap::Default,
        Err(_) => Keymap::Unknown,
    }
}

/// One `-c key=value`: the dotted key path and the value, which is TOML or else a plain string.
fn override_names_keymap(key: &str, value: &str) -> bool {
    let segments: Vec<&str> = key.split('.').collect();
    if segments.contains(&"interrupt_turn") || segments.windows(2).any(|w| w == ["tui", "keymap"]) {
        return true;
    }
    match format!("v = {value}").parse::<toml::Table>() {
        Ok(table) => names_keymap(&table, segments.last().copied().unwrap_or("")),
        Err(_) => false,
    }
}

fn worse(a: Keymap, b: Keymap) -> Keymap {
    match (a, b) {
        (Keymap::Customized, _) | (_, Keymap::Customized) => Keymap::Customized,
        (Keymap::Unknown, _) | (_, Keymap::Unknown) => Keymap::Unknown,
        _ => Keymap::Default,
    }
}

pub fn keymap(input: &KeymapInput) -> Keymap {
    let launch = launch_args::parse(input.argv);
    if launch.overrides.iter().any(|(k, v)| override_names_keymap(k, v)) {
        return Keymap::Customized;
    }
    let mut result = Keymap::Default;
    let mut files: Vec<PathBuf> = vec![input.home.join("config.toml")];
    files.extend(input.system_files.iter().cloned());
    match &launch.profile {
        Profile::Absent => {}
        Profile::Invalid => return Keymap::Unknown,
        Profile::Named(name) if name.contains('/') || name.starts_with('.') => return Keymap::Unknown,
        Profile::Named(name) => files.push(input.home.join(format!("{name}.config.toml"))),
    }
    for dir in input.directories {
        let mut roots = vec![dir.clone()];
        if let Some(moved) = launch.working_dir.as_deref() {
            roots.push(dir.join(moved));
        }
        for root in roots {
            files.extend(root.ancestors().map(|d| d.join(".codex/config.toml")));
        }
    }
    for file in &files {
        result = worse(result, read_file(file));
    }
    if input.managed_markers.iter().any(|m| m.exists()) {
        result = worse(result, Keymap::Unknown);
    }
    result
}

/// The version the LIVE executable image printed for `--version` (`codex-cli 0.174.0`). A different type
/// from the build recorded in a rollout head, which is history: a conversation resumed under a newer
/// build keeps its old head. Only this type can sign an Esc permit, and it can only be made from the
/// output of the image itself, so the caller proves the image (identity before and after the run) and
/// this proves what it said.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunningExecutableVersion(String);

impl RunningExecutableVersion {
    /// Exactly `codex-cli <dotted version>`: a wrapper, a launcher or any other output is not evidence.
    pub fn parse(output: &str) -> Option<Self> {
        let mut words = output.split_whitespace();
        match (words.next(), words.next(), words.next()) {
            (Some("codex-cli"), Some(v), None) => {
                let parts: Vec<&str> = v.split('.').collect();
                let numbered = parts.iter().all(|p| p.chars().next().is_some_and(|c| c.is_ascii_digit()));
                (parts.len() >= 3 && numbered).then(|| Self(v.to_string()))
            }
            _ => None,
        }
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Whether this is the build whose interrupt key and record shapes were audited (0.174.x).
    pub fn permits_interrupt(&self) -> bool {
        self.0.starts_with(super::interrupt::VERSION_PREFIX)
    }
}
