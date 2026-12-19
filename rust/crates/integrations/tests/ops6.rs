#![cfg(unix)]
//! Properties of the `.claude.json`, Codex hooks and Harness tools removals that do not need the
//! Swift oracle (byte parity against Swift is tests/run-rmparity-tests.sh, ops6 cases).
use std::fs;
use std::path::PathBuf;
use tally_integrations::ops::{claude_state, codex_hooks};

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-ops6-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

// The two MCP write-back cases below order keys the way macOS does; the Linux writer refuses.
#[cfg(target_os = "macos")]
const OURS: &str = r#"{"type":"stdio","command":"/A/tally","args":["mcp-serve"],"env":{}}"#;

#[cfg(target_os = "macos")]
#[test]
fn only_our_server_leaves_and_a_foreign_one_under_our_name_stays() {
    let dir = scratch("mcp");
    let file = dir.join("state.json");
    fs::write(&file, format!(r#"{{"n":1,"mcpServers":{{"tally":{OURS},"other":{{"command":"x"}}}}}}"#)).unwrap();
    assert!(claude_state::remove_mcp_server(&file).unwrap());
    let text = fs::read_to_string(&file).unwrap();
    assert!(text.contains("\"other\"") && !text.contains("mcp-serve"), "{text}");
    let foreign = r#"{"mcpServers":{"tally":{"command":"/x/fork","args":["serve"]}}}"#;
    fs::write(&file, foreign).unwrap();
    assert!(!claude_state::remove_mcp_server(&file).unwrap());
    assert_eq!(fs::read_to_string(&file).unwrap(), foreign);
}

#[test]
fn an_unparseable_state_file_is_refused_and_left_alone() {
    let dir = scratch("bad");
    let file = dir.join("state.json");
    fs::write(&file, "{ nope").unwrap();
    assert!(matches!(claude_state::remove_mcp_server(&file), Err(claude_state::Error::Unreadable)));
    assert_eq!(fs::read_to_string(&file).unwrap(), "{ nope");
}

#[cfg(target_os = "macos")]
#[test]
fn a_file_that_keeps_changing_is_refused_after_the_last_attempt() {
    let dir = scratch("race");
    let file = dir.join("state.json");
    fs::write(&file, format!(r#"{{"mcpServers":{{"tally":{OURS}}}}}"#)).unwrap();
    let result = claude_state::edit_claude_state(&file, 3, |state| {
        use std::io::Write;
        fs::OpenOptions::new().append(true).open(&file).unwrap().write_all(b"\n").unwrap();
        claude_state::state_without_mcp_server(state)
    });
    assert!(matches!(result, Err(claude_state::Error::Unreadable)));
    assert!(fs::read_to_string(&file).unwrap().contains("mcp-serve"));
}

#[test]
fn codex_removal_keeps_the_receipt_when_an_event_has_the_wrong_type() {
    let dir = scratch("codex");
    let hooks = dir.join("hooks.json");
    fs::write(&hooks, r#"{"hooks":{"SessionStart":{"matcher":""}}}"#).unwrap();
    let root = dir.join("tally");
    fs::create_dir_all(&root).unwrap();
    let receipt = format!(r#"{{"command":"c","paths":["{}"]}}"#, hooks.display());
    fs::write(root.join("codex-session-hooks.json"), receipt).unwrap();
    assert!(matches!(codex_hooks::remove(&root), Err(codex_hooks::Error::InvalidEventRemovalPending)));
    assert!(root.join("codex-session-hooks.json").exists());
}
