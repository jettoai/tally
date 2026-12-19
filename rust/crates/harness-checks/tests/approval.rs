// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, to_json, Fixture};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::PathBuf;

const PATCH_TWO_FILES: &str = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: second.txt\n+second\n*** End Patch\n";

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Compact JSON with object keys sorted, the form `json.dumps(sort_keys=True, separators=(",", ":"))` gave.
/// Spelled out so a serde_json `preserve_order` feature elsewhere in the graph cannot change the digest.
fn canonical(value: &Value) -> String {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let rows: Vec<String> = keys.iter().map(|key| format!("{}:{}", to_json(&json!(key)), canonical(&map[*key]))).collect();
            format!("{{{}}}", rows.join(","))
        }
        Value::Array(items) => format!("[{}]", items.iter().map(canonical).collect::<Vec<_>>().join(",")),
        other => to_json(other),
    }
}

fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

fn fixture_command(mode: &str) -> String {
    format!("{} {mode}", quote(env!("CARGO_BIN_EXE_hook_fixture")))
}

fn bash_event(f: &Fixture, command: &str) -> Value {
    f.event("Bash", Some(json!({"command": command})))
}

fn patch_event(f: &Fixture, patch: &str) -> Value {
    f.event("apply_patch", Some(json!({"command": patch})))
}

fn ask_output(reason: &str) -> Value {
    json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask",
                                   "permissionDecisionReason": reason, "additionalContext": "private context"},
           "systemMessage": "private warning"})
}

fn ask(f: &mut Fixture, reason: &str, command: &str) -> String {
    f.hook_source_with(&ask_output(reason), None, "", "PreToolUse", &[]);
    if f.manifest_path.as_os_str().is_empty() {
        f.install();
    }
    let result = f.bridge(Some(bash_event(f, command)), 0, 0, None);
    let specific = &result["hookSpecificOutput"];
    assert_eq!(specific["permissionDecision"], "deny");
    assert!(!to_json(result.json()).contains("private"));
    assert!(specific.get("updatedInput").is_none());
    specific["permissionDecisionReason"].as_str().expect("reason").to_string()
}

#[test]
fn ask_explains_the_block_without_delegating_the_operation() {
    let mut f = Fixture::new();
    let message = ask(&mut f, "Protected branch requires review", "true");
    for part in ["Protected branch requires review", "[needs-approval]", "Do not retry", "manually"] {
        assert!(message.contains(part), "missing {part:?} in {message:?}");
    }
}

#[test]
fn event_cannot_select_an_interactive_adapter() {
    let mut f = Fixture::new();
    ask(&mut f, "Review this action", "true");
    let mut event = f.event("Bash", None);
    event["provider"] = json!("claude");
    event["tally_provider"] = json!("claude");
    event["interactive"] = json!(true);
    event["permission_mode"] = json!("interactive");
    let result = f.bridge(Some(event), 0, 0, None);
    assert_eq!(result["hookSpecificOutput"]["permissionDecision"], "deny");
    assert!(result["hookSpecificOutput"]["permissionDecisionReason"].as_str().unwrap().contains("[needs-approval]"));
}

#[test]
fn ask_routes_matching_reference_to_user_review_without_copying_commands() {
    let mut f = Fixture::new();
    let reference = sha256_hex(b"true")[..12].to_string();
    let reason = format!("Review required for this branch\nFingerprint hash={reference}\n    sudo /example/bin/approve-mint {reference}\nCLAUDE_APPROVED=not-a-real-grant");
    let message = ask(&mut f, &reason, "true");
    assert!(message.contains("Review required for this branch"), "{message:?}");
    assert!(message.contains(&reference), "{message:?}");
    assert!(message.contains("mint:"), "{message:?}");
    for value in ["sudo", "approve-mint", "CLAUDE_APPROVED", "not-a-real-grant"] {
        assert!(!message.contains(value), "{value:?} leaked into {message:?}");
    }
    let mismatch = ask(&mut f, &reason, "false");
    assert!(!mismatch.contains(&reference), "{mismatch:?}");
    assert!(!mismatch.contains("mint:"), "{mismatch:?}");
}

#[test]
fn ask_never_relays_a_credential_or_terminal_escape_as_the_reason() {
    let mut f = Fixture::new();
    for value in ["token=fixtureSecret", "Authorization: Bearer fixtureSecret", "review\x1b[2KfixtureSecret",
                  "review\u{202e}fixtureSecret", "sudo fixtureSecret",
                  // Same shapes with a word the product's keyword list ("secret") does not catch, so each case
                  // reaches only the guard it names: control and bidi characters, '=', and the sudo keyword.
                  "review\x1b[2KfixtureValue", "review\u{202e}fixtureValue", "key=fixtureValue", "sudo fixtureValue"] {
        eprintln!("case reason={value:?}");
        let message = ask(&mut f, value, "true");
        for relayed in ["fixtureSecret", "fixtureValue"] {
            assert!(!message.contains(relayed), "reason={value:?} relayed as {message:?}");
        }
    }
}

#[test]
fn file_approval_cannot_offer_a_shell_review_reference() {
    let mut f = Fixture::new();
    let reference = sha256_hex(b"true")[..12].to_string();
    f.hook_source_with(&json!({"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "ask",
        "permissionDecisionReason": format!("Review file changes\nFingerprint hash={reference}\nsudo /example/approve-mint {reference}")}}),
        None, "", "PreToolUse", &[]);
    f.install();
    let event = f.event("Edit", Some(json!({"command": "true", "file_path": "config.json", "old_string": "a", "new_string": "b"})));
    let result = f.bridge(Some(event), 0, 0, None);
    let specific = &result["hookSpecificOutput"];
    assert_eq!(specific["permissionDecision"], "deny");
    let reason = specific["permissionDecisionReason"].as_str().unwrap();
    assert!(reason.contains("Review file changes"), "{reason:?}");
    assert!(!reason.contains(&reference), "{reason:?}");
    // The product prints its own digest, never the hook's: a file tool has none, so the reference step must be absent.
    assert!(!reason.contains("mint:"), "{reason:?}");
}

fn prepare(f: &mut Fixture) -> Value {
    f.hook_source_with(&json!({"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "ask",
        "permissionDecisionReason": "sudo approve-mint fixture; CLAUDE_APPROVED=fixture",
        "additionalContext": "source approval context"}, "systemMessage": "source approval message"}),
        None, "", "PreToolUse", &[]);
    f.install();
    patch_event(f, "*** Begin Patch\n*** Add File: config.json\n+{}\n*** End Patch\n")
}

fn assert_unsupported(f: &Fixture, event: &Value) {
    let tool = event["tool_name"].as_str().unwrap();
    let result = f.bridge(Some(event.clone()), 0, 0, None);
    let specific = &result["hookSpecificOutput"];
    assert_eq!(specific["permissionDecision"], "deny", "tool={tool}");
    assert!(specific["permissionDecisionReason"].as_str().unwrap().contains("does not support"), "tool={tool}");
    assert!(specific.get("additionalContext").is_none(), "tool={tool}");
    assert!(result.json().get("systemMessage").is_none(), "tool={tool}");
    let text = to_json(result.json());
    for instruction in ["sudo", "CLAUDE_APPROVED", "Request:", "source approval"] {
        assert!(!text.contains(instruction), "tool={tool}: {instruction:?} in {text}");
    }
}

#[test]
fn ask_blocks_commands_and_file_tools_without_relaying_approval_instructions() {
    let mut f = Fixture::new();
    let patch = prepare(&mut f);
    let config = p(&f.project.join("config.json")).to_string();
    let events = [f.event("Bash", None), patch,
                  f.event("Write", Some(json!({"file_path": config, "content": "{}"}))),
                  f.event("Edit", Some(json!({"file_path": config, "old_string": "a", "new_string": "b"})))];
    for event in &events {
        assert_unsupported(&f, event);
    }
    assert!(!f.manifest_path.parent().unwrap().join("approvals").exists());
}

/// The schema-1 binding the retired file-approval adapter emitted.
fn legacy_grant(f: &Fixture, event: &Value) -> PathBuf {
    let digest = |value: &Value| sha256_hex(canonical(value).as_bytes());
    let entry = &f.manifest["hooks"][0];
    let path = p(&f.project.join("config.json")).to_string();
    let binding = json!({"session": event["session_id"], "cwd": p(&f.project), "tool": event["tool_name"],
                         "codexHome": p(&f.target), "agentID": null, "agentType": null,
                         "inputHash": digest(&event["tool_input"]),
                         "files": [{"path": path, "resolved": path, "state": "missing"}],
                         "entry": entry["id"], "definitionHash": entry["definitionHash"],
                         "installation": f.manifest["location"]["identifier"], "generation": f.manifest["generation"]});
    let record = f.manifest_path.parent().unwrap().join("approvals").join(f.manifest["generation"].as_str().unwrap())
        .join(format!("{}.json", digest(&binding)));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    f.write_json(&record, &json!({"schema": 1, "binding": binding, "state": "granted", "created": now,
                                  "expires": now + 900.0, "authorizationReference": "fixture-user-turn"}));
    record
}

#[test]
fn historical_grant_is_preserved_but_cannot_authorize_or_be_consumed() {
    let mut f = Fixture::new();
    let event = prepare(&mut f);
    let record = legacy_grant(&f, &event);
    let before = fs::read(&record).unwrap();
    assert_unsupported(&f, &event);
    assert_unsupported(&f, &event);
    assert_eq!(fs::read(&record).unwrap(), before);
    assert!(!f.project.join("config.json").exists());
}

#[test]
fn removed_grant_command_cannot_change_historical_record() {
    let mut f = Fixture::new();
    let event = prepare(&mut f);
    let record = legacy_grant(&f, &event);
    let before = fs::read(&record).unwrap();
    f.run_cli(&["harness", "grant"], 2);
    let stem = record.file_stem().unwrap().to_str().unwrap();
    f.run_cli(&["harness", "grant", "--manifest", p(&f.manifest_path), "--request", stem,
                "--authorization", "fixture-user-turn"], 2);
    assert_eq!(fs::read(&record).unwrap(), before);
}

#[test]
fn hard_deny_remains_enforced_despite_historical_grant() {
    let mut f = Fixture::new();
    let event = prepare(&mut f);
    legacy_grant(&f, &event);
    f.hook_source_with(&json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                      "permissionDecisionReason": "hard deny"}}),
                       None, "", "PreToolUse", &[]);
    assert_eq!(f.bridge(Some(event), 0, 0, None)["hookSpecificOutput"]["permissionDecisionReason"], "hard deny");
}

#[test]
fn hard_deny_on_second_file_takes_priority_over_first_file_ask() {
    let mut f = Fixture::new();
    // The decision command lives in the source home, so the inventory observes it like the original's script.
    let script = f.source.join("decision");
    fs::create_dir_all(&f.source).unwrap();
    fs::copy(env!("CARGO_BIN_EXE_hook_fixture"), &script).unwrap();
    f.hook_source_with(&json!({}), Some(&format!("{} decide-second", quote(p(&script)))), "Write|Edit", "PreToolUse", &[]);
    f.install();
    let result = f.bridge(Some(patch_event(&f, PATCH_TWO_FILES)), 0, 0, None);
    assert_eq!(result["hookSpecificOutput"]["permissionDecisionReason"], "deny");
    assert!(!f.manifest_path.parent().unwrap().join("approvals").exists());
}

#[test]
fn multi_file_patch_checks_second_file() {
    let mut f = Fixture::new();
    f.hook_source_with(&json!({}), Some(&fixture_command("block-second")), "Write|Edit", "PreToolUse", &[]);
    f.install();
    let result = f.bridge(Some(patch_event(&f, PATCH_TWO_FILES)), 0, 0, None);
    assert_eq!(result["hookSpecificOutput"]["permissionDecision"], "deny");
}

fn probe_patch(f: &Fixture, patch: &str, code: i32) -> common::Out {
    f.run_json(&["probe-patch"], &patch_event(f, patch), code)
}

#[test]
fn hunks_do_not_join_across_files() {
    let f = Fixture::new();
    let patch = "*** Begin Patch\n*** Update File: first.txt\n@@\n-old\n+new\n@@\n-older\n+newer\n*** Add File: second.txt\n+second\n*** End Patch\n";
    let out = probe_patch(&f, patch, 0);
    let rows = out.json().as_array().unwrap();
    assert_eq!(rows.len(), 3);
    assert_eq!(rows[0]["tool_input"]["old_string"], "old\n");
    assert_eq!(rows[1]["tool_input"]["old_string"], "older\n");
    assert_eq!(rows[2]["tool_input"]["content"], "second\n");
}

#[test]
fn delete_move_and_empty_file_have_path_events() {
    let f = Fixture::new();
    let patch = "*** Begin Patch\n*** Delete File: deleted.txt\n*** Update File: old.txt\n*** Move to: moved.txt\n@@\n-old\n+new\n*** Add File: empty.txt\n*** End Patch\n";
    let out = probe_patch(&f, patch, 0);
    let rows = out.json().as_array().unwrap();
    assert_eq!(rows.len(), 4);
    assert_eq!(rows[0]["tally_patch_operation"], "delete");
    assert!(rows[0]["tool_input"].get("content").is_none());
    assert_eq!(rows[2]["tally_patch_operation"], "move-destination");
    assert!(rows[3]["tool_input"]["file_path"].as_str().unwrap().ends_with("empty.txt"));
    assert_eq!(rows[3]["tool_input"]["content"], "");
}

#[test]
fn move_without_text_changes_still_checks_edit_source() {
    let f = Fixture::new();
    let out = probe_patch(&f, "*** Begin Patch\n*** Update File: old.txt\n*** Move to: moved.txt\n*** End Patch\n", 0);
    let names: Vec<&str> = out.json().as_array().unwrap().iter().map(|row| row["tool_name"].as_str().unwrap()).collect();
    assert_eq!(names, ["Edit", "Write"]);
}

#[test]
fn patch_with_unrecognized_envelope_fails_closed() {
    let f = Fixture::new();
    probe_patch(&f, "*** Begin Patch\n*** Unknown: a\n*** End Patch\n", 2);
    // The first form is rejected before any file header; this one reaches the unrecognized-line branch itself.
    probe_patch(&f, "*** Begin Patch\n*** Add File: a.txt\n*** Unknown: a\n*** End Patch\n", 2);
}
