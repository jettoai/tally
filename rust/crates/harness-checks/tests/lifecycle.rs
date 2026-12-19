// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, to_json, tree, Fixture};
use serde_json::Value;
use std::fs;

fn lifecycle(f: &Fixture, verb: &str, code: i32) -> common::Out {
    f.run_cli(&["harness", "tools", &format!("lifecycle-{verb}"), "--source-home", p(&f.source), "--target-home", p(&f.target),
                "--skills-root", p(&f.skills), "--state-root", p(&f.state)], code)
}

#[test]
fn lifecycle_and_idempotence() {
    let f = Fixture::new();
    assert_eq!(lifecycle(&f, "doctor", 0)["state"], "not-installed");
    assert!(!f.state.exists());
    assert_eq!(lifecycle(&f, "install", 0)["state"], "installed");
    let manifest = f.state.join("tools/manifest.json");
    let before = fs::read(&manifest).unwrap();
    let files = tree(&f.state);
    assert_eq!(lifecycle(&f, "install", 0)["state"], "installed");
    assert_eq!(fs::read(&manifest).unwrap(), before);
    assert_eq!(tree(&f.state), files);
    fs::remove_file(f.skills.join("tally-harness/SKILL.md")).unwrap();
    assert_eq!(lifecycle(&f, "doctor", 0)["state"], "incomplete");
    assert_eq!(lifecycle(&f, "repair", 0)["state"], "installed");
    let result = lifecycle(&f, "uninstall", 0);
    assert_eq!(result["state"], "not-installed");
    assert_eq!(result["retainedAdaptations"], 0);
}

#[test]
fn partial_override_is_rejected() {
    let f = Fixture::new();
    f.run_cli(&["harness", "tools", "lifecycle-doctor", "--state-root", p(&f.state)], 2);
    assert!(!f.state.exists());
}

#[test]
fn unreadable_project_receipt_is_counted_and_preserved() {
    let f = Fixture::new();
    let receipt = f.state.join("a".repeat(64)).join("manifest.json");
    f.write(&receipt, "broken");
    assert_eq!(lifecycle(&f, "install", 0)["retainedAdaptations"], 1);
    assert_eq!(lifecycle(&f, "uninstall", 0)["retainedAdaptations"], 1);
    assert_eq!(fs::read_to_string(&receipt).unwrap(), "broken");
}

#[test]
fn all_removes_user_and_project_adaptations_keeps_user_text() {
    let f = Fixture::new();
    lifecycle(&f, "install", 0);
    fs::write(f.target.join("AGENTS.md"), "keep this\n").unwrap();
    f.harness("install", &[], 0);
    let git = std::process::Command::new("git").args(["init", "-q", p(&f.project)]).status().unwrap();
    assert!(git.success());
    fs::create_dir(f.project.join(".claude")).unwrap();
    let mut args = vec!["harness", "install", "--scope", "project", "--project", p(&f.project)];
    args.extend(f.options[2..].iter().map(String::as_str));
    args.push("--confirm-git-visible");
    f.run_cli(&args, 0);
    assert_eq!(lifecycle(&f, "doctor", 0)["retainedAdaptations"], 2);
    assert_eq!(lifecycle(&f, "uninstall-all", 0)["retainedAdaptations"], 0);
    assert_eq!(fs::read_to_string(f.target.join("AGENTS.md")).unwrap(), "keep this\n");
    assert!(!f.project.join("AGENTS.md").exists());
    assert_eq!(lifecycle(&f, "uninstall-all", 0)["state"], "not-installed");
}

fn redirect(document: &mut Value, kind: &str, victim: &std::path::Path) {
    let row = document["files"].as_array_mut().unwrap().iter_mut().find(|row| row["kind"] == kind).unwrap();
    row["path"] = Value::String(p(victim).into());
}

#[test]
fn all_rejects_redirected_receipt_before_removal() {
    let f = Fixture::new();
    lifecycle(&f, "install", 0);
    let receipt = std::path::PathBuf::from(f.harness("install", &[], 0)["manifest"].as_str().unwrap());
    let mut document: Value = serde_json::from_slice(&fs::read(&receipt).unwrap()).unwrap();
    let original = fs::read(f.target.join("AGENTS.md")).unwrap();
    let victim = f.root.join("untouched");
    fs::write(&victim, &original).unwrap();
    redirect(&mut document, "instructions", &victim);
    f.write_json(&receipt, &document);
    lifecycle(&f, "uninstall-all", 2);
    assert_eq!(fs::read(&victim).unwrap(), original);
    assert!(f.state.join("tools/manifest.json").exists());
    assert_eq!(fs::read(&receipt).unwrap(), to_json(&document).into_bytes());
}

#[test]
fn all_with_hooks_and_user_edits() {
    let mut f = Fixture::new();
    f.hook_source();
    lifecycle(&f, "install", 0);
    f.install();
    let instructions = f.target.join("AGENTS.md");
    let mut text = fs::read_to_string(&instructions).unwrap();
    text.push_str("my additions\n");
    fs::write(&instructions, &text).unwrap();
    assert_eq!(lifecycle(&f, "uninstall-all", 0)["retainedAdaptations"], 0);
    let after = fs::read_to_string(&instructions).unwrap();
    assert!(after.contains("my additions"));
    assert!(!after.contains("tally-harness"));
    assert!(f.config.exists());
}

#[test]
fn tools_cannot_redirect_cleanup_to_an_unrelated_file() {
    let f = Fixture::new();
    lifecycle(&f, "install", 0);
    let receipt = f.state.join("tools/manifest.json");
    let mut document: Value = serde_json::from_slice(&fs::read(&receipt).unwrap()).unwrap();
    let original = fs::read(f.skills.join("tally-harness/SKILL.md")).unwrap();
    let victim = f.root.join("unrelated");
    fs::write(&victim, &original).unwrap();
    redirect(&mut document, "tools-skill", &victim);
    f.write_json(&receipt, &document);
    lifecycle(&f, "uninstall", 2);
    lifecycle(&f, "uninstall-all", 2);
    assert_eq!(fs::read(&victim).unwrap(), original);
    assert_eq!(fs::read(f.skills.join("tally-harness/SKILL.md")).unwrap(), original);
    assert!(receipt.exists());
}
