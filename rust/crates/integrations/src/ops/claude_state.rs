//! Taking Tally's MCP server out of a `.claude.json`: a port of `IntegrationsStore.removeMCPServer`
//! (`editClaudeState` plus `stateWithoutMCPServer`, Tally/Stores/IntegrationsMCPServer.swift).
//! The document is another program's: bytes that exist and do not parse are never replaced, and
//! the edit is re-run when the file changed between reading it and writing it.
use super::harness_io::write_atomic;
use super::owned_files::file_data;
use super::settings_hooks::{with, without};
use crate::json::foundation::{write, Style};
use crate::json::{scan::parse_foundation, value::Json};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

const SERVER_NAME: &str = "tally";
const SERVE_COMMAND: &str = "mcp-serve";

#[derive(Debug)]
pub enum Error {
    /// Swift `NSError` code 6: the file exists but cannot be read or parsed, or it kept changing
    /// under every attempt. The file is left as it was.
    Unreadable,
    /// The document holds a value Foundation's writer was not measured for (BLINDSPOTS.md).
    Unsupported,
    Io(std::io::Error),
}

/// `isOurMCPServer`: our one subcommand, run by a binary called `tally`.
fn is_ours(entry: Option<&Json>) -> bool {
    let Some(entry @ Json::Object(_)) = entry else { return false };
    let args_ok = matches!(entry.get("args"), Some(Json::Array(a))
        if matches!(a.as_slice(), [Json::String(s)] if s == SERVE_COMMAND));
    let command_ok = matches!(entry.get("command"), Some(Json::String(c))
        if Path::new(c).file_name().is_some_and(|n| n == SERVER_NAME));
    args_ok && command_ok
}

/// `stateWithoutMCPServer`: None when there is nothing of ours to take out. The `mcpServers` block
/// goes when ours was its only server.
pub fn state_without_mcp_server(state: &Json) -> Option<Json> {
    let (Json::Object(members), Some(block @ Json::Object(servers))) = (state, state.get("mcpServers")) else {
        return None;
    };
    if !is_ours(block.get(SERVER_NAME)) {
        return None;
    }
    let rest = without(servers, SERVER_NAME);
    Some(Json::Object(if rest.is_empty() {
        without(members, "mcpServers")
    } else {
        with(members, "mcpServers", Json::Object(rest))
    }))
}

/// `resolvingSymlinksInPath`: the real path when the file exists, the path itself otherwise.
fn resolve(file: &Path) -> PathBuf {
    fs::canonicalize(file).unwrap_or_else(|_| file.to_path_buf())
}

fn fingerprint(target: &Path) -> Option<(u64, SystemTime)> {
    let meta = fs::metadata(target).ok()?;
    Some((meta.len(), meta.modified().ok()?))
}

/// `editClaudeState`: read, apply `edit`, write back atomically. True when the file changed; an
/// edit that returns None is a no-op. A size-and-mtime fingerprint is taken before reading and
/// asked again just before the write; a change means the edit is applied again to what the other
/// writer left, up to `attempts` times.
pub fn edit_claude_state(
    file: &Path,
    attempts: usize,
    mut edit: impl FnMut(&Json) -> Option<Json>,
) -> Result<bool, Error> {
    let target = resolve(file);
    let tries = attempts.max(1);
    for attempt in 1..=tries {
        let before = fingerprint(&target);
        let mut state = Json::Object(Vec::new());
        // `receiptFileData`: absent only for ENOENT/ENOTDIR; anything else that cannot be looked at is a refusal.
        if let Some(data) = file_data(&target).map_err(|_| Error::Unreadable)? {
            if !data.is_empty() {
                state = match parse_foundation(&data) {
                    Some(value @ Json::Object(_)) => value,
                    _ => return Err(Error::Unreadable),
                };
            }
        }
        let Some(merged) = edit(&state) else { return Ok(false) };
        let out = write(&merged, Style::PrettySerialization).map_err(|_| Error::Unsupported)?;
        if let Some(dir) = target.parent() {
            fs::create_dir_all(dir).map_err(Error::Io)?;
        }
        // Mutation: write without asking again whether the file changed.
        #[cfg(feature = "mutant-fingerprint")]
        let before = fingerprint(&target);
        if before != fingerprint(&target) {
            if attempt == tries {
                return Err(Error::Unreadable);
            }
            continue;
        }
        write_atomic(&target.to_string_lossy(), &out).map_err(Error::Io)?;
        return Ok(true);
    }
    Err(Error::Unreadable)
}

/// `removeMCPServer(in:)`.
pub fn remove_mcp_server(file: &Path) -> Result<bool, Error> {
    edit_claude_state(file, 3, state_without_mcp_server)
}
