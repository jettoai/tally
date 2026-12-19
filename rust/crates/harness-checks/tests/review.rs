// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, Fixture};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

fn fixture_command(args: &str) -> String {
    format!("{} {args}", quote(env!("CARGO_BIN_EXE_hook_fixture")))
}

fn strings(value: &Value) -> Vec<&str> {
    value.as_array().expect("array").iter().map(|item| item.as_str().expect("string")).collect()
}

/// Registrations the bridge wrote for Codex PreToolUse, i.e. entries that run through `--entry`.
fn native_pre_tool_rows(manifest: &Value) -> usize {
    manifest["registrations"].as_array().unwrap().iter()
        .filter(|row| row["provider"] == "codex" && row["event"] == "PreToolUse"
            && row["command"].as_str().is_some_and(|command| command.contains("--entry")))
        .count()
}

#[test]
fn claude_integrations_are_reported_but_not_bridged_or_removed() {
    let mut f = Fixture::new();
    let verbs = ["agents", "knock", "artifact", "notify", "tally", "switch", "model"];
    let binaries = ["/usr/local/bin/tally", "\"/Applications/Tally Dev.app/Contents/MacOS/tally\"",
                    "'/Applications/Tally Dev.app/Contents/MacOS/tally'", "tally"];
    let commands: Vec<String> = verbs.iter().flat_map(|verb| binaries.iter().map(move |binary| format!("{binary} hook-{verb} Stop"))).collect();
    let foreign = ["/opt/bin/my-hook-agents Stop", "/opt/bin/not-tally hook-agents Stop",
                   "/usr/local/bin/tally hook-agents-helper", "echo tally hook-agents Stop", "/usr/local/bin/tally status"];
    let hooks: Vec<Value> = commands.iter().map(String::as_str).chain(foreign).map(|c| json!({"type": "command", "command": c})).collect();
    f.write_json(&f.config, &json!({"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": hooks}]}}));
    let original = fs::read(&f.config).unwrap();
    let plan = f.harness("plan", &[], 0);
    let rows = plan["hooks"].as_array().unwrap();
    assert_eq!(rows.len(), commands.len() + foreign.len());
    for row in &rows[..commands.len()] {
        assert!(row["disposition"] == "needs-adaptation" && row["reason"].as_str().unwrap().contains("Claude-specific"), "{row}");
    }
    for row in &rows[commands.len()..] {
        assert_eq!(row["disposition"], "protocol-candidate", "{row}");
    }
    f.install();
    assert_eq!(native_pre_tool_rows(&f.manifest), foreign.len());
    f.harness("remove", &[], 0);
    assert_eq!(fs::read(&f.config).unwrap(), original);
}

/// Every `L("...")` key whose text holds no quote or backslash, the same set as the regex `L\("([^"\\]*)"\)`.
fn localized_keys(source: &str) -> BTreeSet<String> {
    let mut keys = BTreeSet::new();
    for (at, marker) in source.match_indices("L(\"") {
        let rest = &source[at + marker.len()..];
        if let Some(end) = rest.find(['"', '\\']) {
            if rest[end..].starts_with("\")") {
                keys.insert(rest[..end].to_string());
            }
        }
    }
    keys
}

#[test]
fn harness_settings_labels_have_four_translated_localizations() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(3).expect("repo root");
    let mut source = String::new();
    for file in ["Tally/Views/SettingsCodexHarness.swift", "Tally/Views/SettingsIntegrationsPane.swift"] {
        source += &fs::read_to_string(root.join(file)).unwrap_or_else(|e| panic!("{file}: {e}"));
    }
    let keys = localized_keys(&source);
    for key in ["Checking…", "Harness", "Harness tools"] {
        assert!(keys.contains(key), "{key:?} not among {keys:?}");
    }
    let catalog: Value = serde_json::from_slice(&fs::read(root.join("Tally/Resources/Localizable.xcstrings")).unwrap()).unwrap();
    for key in &keys {
        for locale in ["zh-Hant", "zh-Hans", "ja", "ko"] {
            let unit = &catalog["strings"][key]["localizations"][locale]["stringUnit"];
            assert_eq!(unit["state"], "translated", "key={key:?} locale={locale}");
            assert!(unit["value"].as_str().is_some_and(|value| !value.is_empty()), "key={key:?} locale={locale}");
        }
    }
}

#[test]
fn catch_all_and_named_matchers_receive_their_patch_representations() {
    let mut f = Fixture::new();
    let patch = "*** Begin Patch\n*** Add File: first.txt\n+first\n*** Add File: second.txt\n+second\n*** End Patch\n";
    let log = f.root.join("events.jsonl");
    let command = fixture_command(&format!("log {}", quote(p(&log))));
    let cases: [(&str, &[&str]); 4] = [("", &["apply_patch", "Write", "Write"]), ("*", &["apply_patch", "Write", "Write"]),
                                       ("Bash|Edit|Write", &["Write", "Write"]), ("apply_patch", &["apply_patch"])];
    for (matcher, names) in cases {
        eprintln!("case matcher={matcher:?}");
        f.hook_source_with(&json!({}), Some(&command), matcher, "PreToolUse", &[]);
        f.install();
        f.bridge(Some(f.event("apply_patch", Some(json!({"command": patch})))), 0, 0, None);
        let rows: Vec<Value> = fs::read_to_string(&log).unwrap().lines().map(|line| serde_json::from_str(line).unwrap()).collect();
        let tools: Vec<&str> = rows.iter().map(|row| row["tool_name"].as_str().unwrap()).collect();
        assert_eq!(tools, names, "matcher={matcher:?}");
        if names[0] == "apply_patch" {
            assert_eq!(rows[0]["tool_input"]["command"], patch, "matcher={matcher:?}");
        }
        f.harness("remove", &[], 0);
        fs::remove_file(&log).unwrap();
    }
}

#[test]
fn catch_all_raw_patch_deny_is_not_lost_to_file_projection() {
    let mut f = Fixture::new();
    f.hook_source_with(&json!({}), Some(&fixture_command("block-raw")), "", "PreToolUse", &[]);
    f.install();
    let event = f.event("apply_patch", Some(json!({"command": "*** Begin Patch\n*** Add File: first.txt\n+first\n*** End Patch\n"})));
    assert_eq!(f.bridge(Some(event), 0, 0, None)["hookSpecificOutput"]["permissionDecisionReason"], "raw patch");
}

#[test]
fn source_receives_custom_environment_and_provider_namespace() {
    let mut f = Fixture::new();
    f.hook_source_with(&json!({}), Some("test \"$CUSTOM_SOURCE_CONTEXT\" = retained && test \"$TALLY_HARNESS_PROVIDER\" = codex"),
                       "", "PreToolUse", &[]);
    f.install();
    let mut env = f.env_vars();
    env.push(("CUSTOM_SOURCE_CONTEXT".into(), "retained".into()));
    f.bridge(None, 0, 0, Some(env));
}

fn set_option(f: &mut Fixture, name: &str, value: String) {
    let at = f.options.iter().position(|option| option == name).expect(name);
    f.options[at + 1] = value;
}

#[test]
fn other_state_root_does_not_bridge_product_inbox_hooks() {
    let mut f = Fixture::new();
    f.hook_source_with(&json!({}), None, "Bash", "PreToolUse", &[]);
    let mut args = vec!["harness", "tools", "install"];
    args.extend(f.options[2..].iter().map(String::as_str));
    f.run_cli(&args, 0);
    for (name, dir) in [("--state-root", "state-B"), ("--target-home", "codex-B"), ("--skills-root", "skills-B")] {
        let value = p(&f.root.join(dir)).to_string();
        set_option(&mut f, name, value);
    }
    let plan = f.harness("plan", &[], 0);
    let owned: Vec<&Value> = plan["hooks"].as_array().unwrap().iter().filter(|row| row["event"] == "SessionStart" || row["event"] == "Stop").collect();
    assert_eq!(owned.len(), 2);
    for row in owned {
        assert!(row["disposition"] == "needs-adaptation" && row["reason"].as_str().unwrap().contains("Tally-managed"), "{row}");
    }
    f.install();
    let bridged_stop = f.manifest["registrations"].as_array().unwrap().iter()
        .any(|row| row["event"] == "Stop" && row["command"].as_str().is_some_and(|command| command.contains("--entry")));
    assert!(!bridged_stop);
}

#[test]
fn user_local_settings_file_is_explicitly_reported() {
    let f = Fixture::new();
    f.write_json(&f.source.join("settings.local.json"), &json!({"hooks": {"Stop": []}}));
    let plan = f.harness("plan", &[], 0);
    assert!(plan["notices"].as_array().unwrap().iter().any(|notice| notice.as_str().is_some_and(|text| text.contains("settings.local.json"))));
}

#[test]
fn native_deadline_exceeds_source_deadline() {
    let mut f = Fixture::new();
    f.hook_source_with(&json!({}), None, "", "PreToolUse", &[("timeout", json!(12.5))]);
    f.install();
    let native: Value = serde_json::from_slice(&fs::read(f.target.join("hooks.json")).unwrap()).unwrap();
    let timeout = native["hooks"]["PreToolUse"][0]["hooks"][0]["timeout"].as_f64().expect("timeout");
    assert!(timeout > 12.5, "{timeout}");
}

#[test]
fn executable_mode_only_change_reports_drift() {
    let mut f = Fixture::new();
    f.hook_source();
    let script = f.source.join("hooks/gate.sh");
    fs::set_permissions(&script, fs::Permissions::from_mode(0o600)).unwrap();
    f.install();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let status = f.harness("status", &[], 0);
    assert!(status["changes"].as_array().unwrap().iter().any(|change| *change == p(&script)), "{}", status.json());
}

#[test]
fn observation_byte_budget_does_not_accept_partial_inventory() {
    let mut f = Fixture::new();
    f.install();
    let scripts = f.source.join("scripts");
    fs::create_dir(&scripts).unwrap();
    for index in 0..2 {
        fs::File::create(scripts.join(index.to_string())).unwrap().set_len(2_000_000).unwrap();
    }
    let manifest = p(&f.manifest_path);
    let observations = f.run_cli(&["probe-observation", manifest, "10000000"], 0);
    for index in 0..2 {
        let path = scripts.join(index.to_string());
        assert!(observations.contains(p(&path)), "{path:?} missing from {:?}", observations.json());
    }
    assert!(f.run_cli(&["probe-observation", manifest, "3000000"], 2).contains("limit"));
}

fn git(args: &[&str]) {
    let status = std::process::Command::new("git").args(args).status().expect("run git");
    assert!(status.success(), "git {args:?}");
}

fn project_scope(f: &mut Fixture) {
    git(&["init", "-q", p(&f.project)]);
    fs::create_dir(f.project.join(".claude")).unwrap();
    set_option(f, "--scope", "project".into());
    f.options.extend(["--project".to_string(), p(&f.project).to_string()]);
}

#[test]
fn project_git_paths_require_confirmation_and_include_skill_links() {
    let mut f = Fixture::new();
    project_scope(&mut f);
    f.write(&f.project.join(".claude/skills/task/SKILL.md"), "task");
    let plan = f.harness("plan", &["--skill", "task"], 0);
    let visible: BTreeSet<String> = strings(&plan["projectGitVisible"]).into_iter()
        .map(|path| Path::new(path).strip_prefix(&f.project).unwrap().to_str().unwrap().to_string()).collect();
    let expected: BTreeSet<String> = ["AGENTS.md", ".agents/skills/tally-harness/SKILL.md", ".agents/skills/task"].map(String::from).into();
    assert_eq!(visible, expected);
    f.harness("install", &[], 2);
    assert!(!f.project.join(".codex").exists());
    let mut args = vec!["harness", "install"];
    args.extend(f.options.iter().map(String::as_str));
    args.push("--confirm-git-visible");
    f.run_cli(&args, 0);
    f.harness("remove", &[], 0);
}

#[test]
fn ignored_project_paths_need_no_confirmation_but_tracked_files_do() {
    let mut f = Fixture::new();
    project_scope(&mut f);
    f.write(&f.project.join(".gitignore"), ".codex/\n.agents/\nAGENTS.md\n");
    assert_eq!(f.harness("plan", &[], 0)["projectGitVisible"], json!([]));
    f.install();
    f.harness("remove", &[], 0);
    let agents = f.project.join("AGENTS.md");
    f.write(&agents, "tracked");
    git(&["-C", p(&f.project), "add", "-f", "AGENTS.md"]);
    assert_eq!(f.harness("plan", &[], 0)["projectGitVisible"], json!([p(&agents)]));
    f.harness("install", &[], 2);
}

#[test]
fn project_git_failure_does_not_report_an_empty_safe_plan() {
    let mut f = Fixture::new();
    project_scope(&mut f);
    fs::write(f.project.join(".git/config"), "[broken").unwrap();
    assert!(f.harness("plan", &[], 2).contains("git visibility"));
}
