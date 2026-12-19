// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, to_json, Fixture, Out};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

fn configuration(f: &Fixture) -> Value {
    json!({"claudeHomes": [p(&f.source)], "codexHomes": [p(&f.target)],
           "skillsRoot": p(&f.skills), "stateRoot": p(&f.state)})
}

fn tools_with(f: &Fixture, verb: &str, config: &Value, code: i32) -> Out {
    f.run_json(&["probe-tools", verb], config, code)
}

fn tools(f: &Fixture, verb: &str, code: i32) -> Out {
    tools_with(f, verb, &configuration(f), code)
}

fn read_json(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

fn push_home(config: &mut Value, key: &str, home: &Path) {
    config[key].as_array_mut().unwrap().push(json!(p(home)));
}

fn count(value: &Value) -> usize {
    value.as_array().unwrap().len()
}

fn keys(value: &Value) -> BTreeSet<String> {
    value.as_object().unwrap().keys().cloned().collect()
}

fn strings(value: &Value) -> BTreeSet<String> {
    value.as_array().unwrap().iter().map(|item| item.as_str().unwrap().to_string()).collect()
}

/// Python `dict["hooks"]["Stop"][0]["hooks"][0]["timeout"] += 1`.
fn bump_stop_timeout(data: &mut Value) {
    let timeout = &mut data["hooks"]["Stop"][0]["hooks"][0]["timeout"];
    *timeout = match timeout.as_i64() {
        Some(n) => json!(n + 1),
        None => json!(timeout.as_f64().unwrap() + 1.0),
    };
}

fn skill(root: &Path) -> PathBuf {
    root.join("skills/tally-harness/SKILL.md")
}

/// The skill as installed under the shared skills root (Codex side).
fn shared(f: &Fixture) -> PathBuf {
    f.skills.join("tally-harness/SKILL.md")
}

fn public(f: &Fixture, verb: &str, options: &[String], code: i32) -> Out {
    let mut args = vec!["harness", "tools", verb];
    args.extend(options.iter().map(String::as_str));
    f.run_cli(&args, code)
}

/// Holds an exclusive flock on `path` until the returned file is dropped.
fn hold_lock(path: &Path) -> fs::File {
    let file = fs::File::create(path).unwrap();
    assert_eq!(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    file
}

#[test]
fn repair_reconciles_a_retired_shared_home_and_a_new_account() {
    let f = Fixture::new();
    let old = f.root.join("old");
    fs::create_dir(&old).unwrap();
    symlink(&f.config, old.join("settings.json")).unwrap();
    symlink(f.source.join("skills"), old.join("skills")).unwrap();
    let mut config = configuration(&f);
    push_home(&mut config, "claudeHomes", &old);
    tools_with(&f, "install", &config, 0);
    fs::remove_file(old.join("settings.json")).unwrap();
    fs::remove_file(old.join("skills")).unwrap();
    fs::remove_dir(&old).unwrap();
    let new = f.root.join("new");
    fs::create_dir(&new).unwrap();
    let mut revised = configuration(&f);
    push_home(&mut revised, "codexHomes", &new);
    assert_eq!(tools_with(&f, "status", &revised, 0)["state"], "incomplete");
    let result = tools_with(&f, "repair", &revised, 0);
    assert_eq!(result["state"], "installed");
    assert_eq!(result["northStarHook"], "registered");
    assert!(!old.exists());
    let hooks = new.join("hooks.json");
    assert_eq!(count(&read_json(&hooks)["hooks"]["SessionStart"]), 2);
    tools_with(&f, "repair", &revised, 0);
    assert_eq!(count(&read_json(&hooks)["hooks"]["SessionStart"]), 2);
    tools_with(&f, "remove", &revised, 0);
    assert!(!hooks.exists());
    assert_eq!(read_json(&f.config), json!({"hooks": {}}));
}

#[test]
fn repair_restores_missing_skill_and_hook_without_losing_foreign_settings() {
    let f = Fixture::new();
    tools(&f, "install", 0);
    let skill = shared(&f);
    fs::remove_file(&skill).unwrap();
    let hooks = f.target.join("hooks.json");
    let mut data = read_json(&hooks);
    data["foreign"] = json!(true);
    data["hooks"]["Stop"] = json!([]);
    f.write_json(&hooks, &data);
    assert_eq!(tools(&f, "repair", 0)["state"], "installed");
    assert!(skill.is_file());
    assert_eq!(count(&read_json(&hooks)["hooks"]["Stop"]), 1);
    tools(&f, "remove", 0);
    assert_eq!(read_json(&hooks)["foreign"], true);
}

#[test]
fn repair_rejects_user_edits_before_writing() {
    let f = Fixture::new();
    tools(&f, "install", 0);
    let path = shared(&f);
    let mut edited = fs::read(&path).unwrap();
    edited.extend_from_slice(b"custom");
    fs::write(&path, &edited).unwrap();
    tools(&f, "repair", 2);
    assert_eq!(fs::read(&path).unwrap(), edited);
    fs::remove_file(&path).unwrap();
    let hooks = f.target.join("hooks.json");
    let mut data = read_json(&hooks);
    bump_stop_timeout(&mut data);
    f.write_json(&hooks, &data);
    tools(&f, "repair", 2);
    assert!(!path.exists());
    assert_eq!(read_json(&hooks), data);
}

#[test]
fn one_install_makes_skill_available_to_both_without_adapting_policy() {
    let f = Fixture::new();
    f.hook_source_with(&json!({}), Some("echo source-policy"), "", "PreToolUse", &[]);
    let original = fs::read(&f.config).unwrap();
    assert_eq!(tools(&f, "install", 0)["state"], "installed");
    let (claude, codex) = (skill(&f.source), shared(&f));
    let text = fs::read_to_string(&claude).unwrap();
    assert_eq!(text, fs::read_to_string(&codex).unwrap());
    assert!(text.contains("both Claude Code and Codex"));
    assert!(!f.target.join("AGENTS.md").exists());
    assert!(!f.project.join(".codex").exists());
    let hooks = read_json(&f.target.join("hooks.json"))["hooks"].clone();
    assert_eq!(keys(&hooks), BTreeSet::from(["SessionStart".to_string(), "Stop".to_string()]));
    let commands: Vec<String> = hooks.as_object().unwrap().values()
        .flat_map(|groups| groups.as_array().unwrap())
        .map(|row| row["hooks"][0]["command"].as_str().unwrap().to_string()).collect();
    let (north_star, others): (Vec<&String>, Vec<&String>) =
        commands.iter().partition(|command| command.ends_with("'harness' 'tools' 'north-star-hook'"));
    assert_eq!(north_star.len(), 1);
    assert!(others.iter().all(|command| command.contains("'inbox' 'hook'")), "{commands:?}");
    tools(&f, "remove", 0);
    assert_eq!(fs::read(&f.config).unwrap(), original);
    assert!(!claude.exists());
    assert!(!codex.exists());
    assert!(!f.target.join("hooks.json").exists());
}

#[test]
fn separate_account_homes_are_installed_together() {
    let f = Fixture::new();
    let mut config = configuration(&f);
    let (second_claude, second_codex) = (f.root.join("claude2"), f.root.join("codex2"));
    push_home(&mut config, "claudeHomes", &second_claude);
    push_home(&mut config, "codexHomes", &second_codex);
    tools_with(&f, "install", &config, 0);
    assert!(skill(&second_claude).exists());
    assert_eq!(keys(&read_json(&second_codex.join("hooks.json"))["hooks"]),
               BTreeSet::from(["SessionStart".to_string(), "Stop".to_string()]));
    tools_with(&f, "remove", &config, 0);
    assert!(!skill(&second_claude).exists());
    assert!(!second_codex.join("hooks.json").exists());
}

#[test]
fn shared_files_are_deduplicated_and_links_survive() {
    let f = Fixture::new();
    let mut config = configuration(&f);
    let (second_claude, second_codex) = (f.root.join("claude2"), f.root.join("codex2"));
    fs::create_dir(&second_claude).unwrap();
    fs::create_dir(&second_codex).unwrap();
    symlink(&f.config, second_claude.join("settings.json")).unwrap();
    symlink(f.source.join("skills"), second_claude.join("skills")).unwrap();
    symlink(f.target.join("hooks.json"), second_codex.join("hooks.json")).unwrap();
    push_home(&mut config, "claudeHomes", &second_claude);
    push_home(&mut config, "codexHomes", &second_codex);
    tools_with(&f, "install", &config, 0);
    let receipt = read_json(&f.state.join("tools/manifest.json"));
    assert_eq!(count(&receipt["registrations"]), 5);
    assert_eq!(count(&receipt["files"]), 4);
    tools_with(&f, "remove", &config, 0);
    for path in [second_claude.join("settings.json"), second_claude.join("skills"), second_codex.join("hooks.json")] {
        assert!(path.is_symlink(), "{path:?}");
    }
}

#[test]
fn foreign_skill_prevents_both_provider_writes() {
    let f = Fixture::new();
    f.write(&skill(&f.source), "User-owned skill");
    let original = fs::read(&f.config).unwrap();
    tools(&f, "install", 2);
    assert_eq!(fs::read(&f.config).unwrap(), original);
    assert!(!shared(&f).exists());
    assert!(!f.target.join("hooks.json").exists());
}

#[test]
fn tools_then_adapter_can_be_removed_independently() {
    let mut f = Fixture::new();
    f.hook_source();
    tools(&f, "install", 0);
    assert_eq!(count(&f.harness("plan", &[], 0)["hooks"]), 1);
    f.install();
    tools(&f, "remove", 0);
    assert!(shared(&f).exists());
    assert!(!skill(&f.source).exists());
    f.bridge(None, 0, 0, None);
    f.harness("remove", &[], 0);
    assert!(!shared(&f).exists());
}

#[test]
fn removed_source_abstains_but_changed_source_blocks_with_tools() {
    let mut f = Fixture::new();
    f.hook_source();
    tools(&f, "install", 0);
    f.install();
    let mut source = read_json(&f.config);
    source["hooks"].as_object_mut().unwrap().remove("PreToolUse");
    f.write_json(&f.config, &source);
    let abstained = match f.bridge(None, 0, 0, None) {
        Out::Json(value) => to_json(&value),
        Out::Text(text) => to_json(&Value::String(text)),
    };
    assert!(abstained.contains("removed"), "{abstained}");
    assert_eq!(tools(&f, "status", 0)["state"], "installed");
    source["hooks"]["PreToolUse"] = json!([{"hooks": [{"type": "command", "command": "echo changed"}]}]);
    f.write_json(&f.config, &source);
    assert!(f.bridge(None, 2, 0, None).contains("definition changed"));
}

#[test]
fn adapter_then_tools_keep_shared_skill_until_both_removed() {
    let mut f = Fixture::new();
    f.install();
    tools(&f, "install", 0);
    f.harness("remove", &[], 0);
    assert!(shared(&f).exists());
    assert_eq!(tools(&f, "status", 0)["state"], "installed");
    tools(&f, "remove", 0);
    assert!(!shared(&f).exists());
}

#[test]
fn unrelated_settings_survive_and_modified_owned_hook_retains_receipt() {
    let f = Fixture::new();
    tools(&f, "install", 0);
    let path = f.target.join("hooks.json");
    let mut value = read_json(&path);
    value["theme"] = json!("user");
    f.write_json(&path, &value);
    assert_eq!(tools(&f, "status", 0)["state"], "installed");
    value["hooks"]["Stop"][0]["hooks"][0]["timeout"] = json!(99);
    f.write_json(&path, &value);
    tools(&f, "remove", 2);
    assert!(f.state.join("tools/manifest.json").exists());
    assert_eq!(read_json(&path)["theme"], "user");
}

#[test]
fn held_installation_lock_rejects_without_skill_writes() {
    let f = Fixture::new();
    fs::create_dir(&f.state).unwrap();
    {
        let _lock = hold_lock(&f.state.join(".lock"));
        tools(&f, "install", 2);
    }
    assert!(!skill(&f.source).exists());
    assert!(!shared(&f).exists());
}

#[test]
fn public_tools_commands_install_and_remove_both_providers() {
    let f = Fixture::new();
    let options = f.options[2..].to_vec();
    assert_eq!(public(&f, "install", &options, 0)["state"], "installed");
    assert_eq!(public(&f, "remove", &options, 0)["state"], "not-installed");
}

fn receipt_files(receipt: &Path) -> Vec<PathBuf> {
    read_json(receipt)["files"].as_array().unwrap().iter().map(|row| PathBuf::from(row["path"].as_str().unwrap())).collect()
}

#[test]
fn cli_remove_rejects_mismatched_homes_and_skills_without_writes() {
    let f = Fixture::new();
    let options = f.options[2..].to_vec();
    public(&f, "install", &options, 0);
    let receipt = f.state.join("tools/manifest.json");
    let mut paths = vec![receipt.clone()];
    paths.extend(receipt_files(&receipt));
    let snapshot = || -> Vec<(PathBuf, Vec<u8>)> { paths.iter().map(|path| (path.clone(), fs::read(path).unwrap())).collect() };
    let before = snapshot();
    let cases: [&[&str]; 4] = [&["--source-home"], &["--target-home"], &["--skills-root"], &["--source-home", "--target-home"]];
    for flags in cases {
        let mut wrong = options.clone();
        for flag in flags {
            let at = wrong.iter().position(|option| option == flag).unwrap();
            wrong[at + 1] = p(&f.root.join(format!("other-{}", &flag[2..]))).to_string();
        }
        assert!(public(&f, "remove", &wrong, 2).contains("does not match"), "flags={flags:?}");
        assert_eq!(snapshot(), before, "flags={flags:?}");
        let stray = fs::read_dir(&f.root).unwrap().any(|entry| entry.unwrap().file_name().to_string_lossy().starts_with("other-"));
        assert!(!stray, "flags={flags:?}");
    }
    assert_eq!(public(&f, "remove", &options, 0)["state"], "not-installed");
}

#[test]
fn cli_status_uses_recorded_multi_home_configuration() {
    let f = Fixture::new();
    let mut config = configuration(&f);
    push_home(&mut config, "claudeHomes", &f.root.join("claude2"));
    push_home(&mut config, "codexHomes", &f.root.join("codex2"));
    tools_with(&f, "install", &config, 0);
    let status = f.run_cli(&["harness", "tools", "status", "--state-root", p(&f.state)], 0);
    assert_eq!(status["state"], "installed");
    assert_eq!(strings(&status["codexHomes"]), strings(&config["codexHomes"]));
}

#[test]
fn cli_remove_without_home_options_removes_recorded_multi_home_configuration() {
    let f = Fixture::new();
    let mut config = configuration(&f);
    push_home(&mut config, "claudeHomes", &f.root.join("claude2"));
    push_home(&mut config, "codexHomes", &f.root.join("codex2"));
    tools_with(&f, "install", &config, 0);
    let receipt = f.state.join("tools/manifest.json");
    let files = receipt_files(&receipt);
    assert_eq!(f.run_cli(&["harness", "tools", "remove", "--state-root", p(&f.state)], 0)["state"], "not-installed");
    assert!(!receipt.exists());
    assert!(files.iter().filter(|path| **path != f.config).all(|path| !path.exists()));
    assert_eq!(read_json(&f.config), json!({"hooks": {}}));
}

#[test]
fn interrupted_tools_install_restores_original_files_on_remove() {
    let f = Fixture::new();
    let original = fs::read(&f.config).unwrap();
    tools(&f, "install", 0);
    let path = f.state.join("tools/manifest.json");
    let mut receipt = read_json(&path);
    for row in &receipt["files"].as_array().unwrap()[1..] {
        let target = PathBuf::from(row["path"].as_str().unwrap());
        match row.get("backup").and_then(Value::as_str).filter(|backup| !backup.is_empty()) {
            Some(backup) => fs::write(&target, fs::read(backup).unwrap()).unwrap(),
            None => fs::remove_file(&target).unwrap(),
        }
    }
    receipt["phase"] = json!("installing");
    f.write_json(&path, &receipt);
    assert_eq!(tools(&f, "status", 0)["state"], "incomplete");
    tools(&f, "remove", 0);
    assert_eq!(fs::read(&f.config).unwrap(), original);
    assert!(!path.exists());
    assert!(!f.target.join("hooks.json").exists());
    assert!(!skill(&f.source).exists());
}

#[test]
fn modified_tools_skill_is_preserved_with_removal_receipt() {
    let f = Fixture::new();
    tools(&f, "install", 0);
    let path = skill(&f.source);
    let original = fs::read_to_string(&path).unwrap();
    fs::write(&path, format!("{original}User changes\n")).unwrap();
    tools(&f, "remove", 2);
    assert!(fs::read_to_string(&path).unwrap().ends_with("User changes\n"));
    assert!(f.state.join("tools/manifest.json").exists());
    fs::write(&path, &original).unwrap();
    tools(&f, "remove", 0);
    assert!(!path.exists());
}
