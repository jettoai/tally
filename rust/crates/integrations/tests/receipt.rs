#![cfg(unix)]
//! The unified receipt: the component-key truth table (derived from the Swift sources, never
//! hand-listed), the import of the four old ledgers, the projector's behaviour, and the store.
//! Byte parity of the projector against Swift is tests/run-rmparity-tests.sh.
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use tally_integrations::receipt::legacy::{classify, import_legacy, read_legacy, Class, KEYS};
#[cfg(target_os = "macos")]
use tally_integrations::receipt::legacy::project_manifest;
use tally_integrations::receipt::schema::{new_uuid, Edition, Kind, State};
use tally_integrations::receipt::{store, Env};

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn swift_files(dir: &Path, out: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir).unwrap_or_else(|e| panic!("{}: {e}", dir.display())).flatten() {
        let p = entry.path();
        if p.is_dir() { swift_files(&p, out) } else if p.extension().is_some_and(|e| e == "swift") { out.push(p) }
    }
}

/// Every quoted string right after `marker` on `line`, e.g. marker `Manifest = "` on
/// `let completionManifest = "cliCompletion"` gives `cliCompletion`.
fn quoted_after<'a>(line: &'a str, marker: &str) -> Vec<&'a str> {
    line.match_indices(marker).filter_map(|(i, m)| {
        let rest = &line[i + m.len()..];
        rest.find('"').map(|end| &rest[..end])
    }).collect()
}

/// The component keys of the Swift app, read from its sources: the brief's grep population
/// (`Manifest = "` and `manifestKey` under Tally/Stores) plus the literals handed to
/// recordManifest, manifestPaths, `commandManifest:`/`hookManifest:`, and the Codex component.
fn derived_keys() -> (BTreeSet<String>, [usize; 5]) {
    let mut files = Vec::new();
    swift_files(&repo().join("Tally/Stores"), &mut files);
    files.push(repo().join("Tally/Core/CodexSessionHooks.swift"));
    let (mut keys, mut hits, mut shim_cases) = (BTreeSet::new(), [0usize; 5], Vec::new());
    for file in &files {
        let text = std::fs::read_to_string(file).unwrap();
        let in_stores = file.starts_with(repo().join("Tally/Stores"));
        let lines: Vec<&str> = text.lines().collect();
        for (n, line) in lines.iter().enumerate() {
            for (slot, marker) in ["Manifest = \"", "recordManifest(\"", "manifestPaths(\"", "Manifest: \""].iter().enumerate() {
                let found = quoted_after(line, marker);
                hits[slot] += usize::from(!found.is_empty());
                keys.extend(found.into_iter().map(str::to_string));
            }
            if !in_stores { keys.extend(quoted_after(line, "static let component = \"").into_iter().map(str::to_string)) }
            if line.contains("var manifestKey") {
                assert!(line.contains("\\(rawValue)Shim"), "manifestKey changed shape: {line}");
                hits[4] += 1;
                let at = lines[..n].iter().rposition(|l| l.contains("enum Shim")).expect("enum Shim above manifestKey");
                let case = lines[at..n].iter().find(|l| l.trim_start().starts_with("case ")).expect("Shim cases");
                shim_cases.extend(case.trim_start()["case ".len()..].split(',').map(|c| c.trim().to_string()));
            }
        }
    }
    keys.extend(shim_cases.into_iter().map(|c| format!("{c}Shim")));
    (keys, hits)
}

#[test]
fn component_key_truth_table_matches_the_swift_sources_both_ways() {
    let (derived, hits) = derived_keys();
    // Each derivation pattern found something (a per-pattern floor, not a total).
    assert!(hits.iter().all(|h| *h > 0), "a pattern matched nothing: {hits:?}");
    let table: BTreeSet<String> = KEYS.iter().map(|(k, _)| k.to_string()).collect();
    let (unmapped, invented): (Vec<_>, Vec<_>) =
        (derived.difference(&table).collect(), table.difference(&derived).collect());
    assert!(unmapped.is_empty(), "keys the Swift app writes with no import mapping: {unmapped:?}");
    assert!(invented.is_empty(), "keys in the table that no Swift source writes: {invented:?}");
}

fn temp_home() -> PathBuf {
    let home = std::env::temp_dir().join(format!("rm5-{}", new_uuid()));
    std::fs::create_dir_all(home.join(".tally/harness/tools")).unwrap();
    home
}

fn env(home: &Path) -> Env {
    Env::new(home.to_path_buf(), "com.jetto.tally", Edition::Free, 1_796_601_600, "9.9.9")
}

fn put(home: &Path, name: &str, text: &str) {
    let p = home.join(".tally").join(name);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

/// A manifest with every known key (two paths each; a shim gets script + .zshenv) and unknown ones.
fn full_manifest() -> String {
    let mut entries: Vec<String> = KEYS.iter().map(|(k, c)| {
        let paths = match c {
            Class::Shim(_) => r#""/h/.tally/bin/x","/h/.zshenv""#.to_string(),
            _ => format!(r#""/h/{k}/a","/h/{k}/b""#),
        };
        format!(r#""{k}":{{"paths":[{paths}],"installedAt":"t","appVersion":"v"}}"#)
    }).collect();
    entries.push(r#""poolSkill":{"paths":["/h/pool"],"installedAt":"t","appVersion":"v"}"#.into());
    entries.push(r#""claudeAgentHooksV2":{"weird":true}"#.into());
    format!("{{{}}}", entries.join(","))
}

#[test]
fn every_known_key_maps_and_every_unknown_key_is_kept() {
    let home = temp_home();
    put(&home, "manifest.json", &full_manifest());
    let found = read_legacy(&env(&home));
    assert!(found.unreadable.is_empty());
    let mut unknown_keys = found.unknown_keys.clone();
    unknown_keys.sort();
    assert_eq!(unknown_keys, ["claudeAgentHooksV2", "poolSkill"]);
    for (key, class) in KEYS {
        let mine: Vec<_> = found.items.iter().filter(|i| i.source.as_ref().unwrap().legacy.split(',')
            .any(|s| s == format!("manifest.json#{key}"))).collect();
        match class {
            Class::CodexRef => assert!(mine.is_empty(), "{key}"),
            Class::One(kind, provider) => {
                assert_eq!(mine.len(), 2, "{key}");
                assert!(mine.iter().all(|i| i.kind == *kind && i.provider == *provider && i.state == State::Installed), "{key}");
            }
            Class::Shim(_) => {
                assert!(mine.iter().any(|i| i.kind == Kind::ShimScript), "{key}");
                assert!(mine.iter().any(|i| i.kind == Kind::ZshenvBlock), "{key}");
            }
        }
    }
    // Both shims name the one .zshenv; it is a single item that remembers both.
    let zsh: Vec<_> = found.items.iter().filter(|i| i.kind == Kind::ZshenvBlock).collect();
    assert_eq!(zsh.len(), 1);
    assert!(zsh[0].source.as_ref().unwrap().legacy.contains("claudeShim"));
    assert!(zsh[0].source.as_ref().unwrap().legacy.contains("codexShim"));
    // Unknown keys: kept, never to be removed, entry preserved verbatim.
    let unknown: Vec<_> = found.items.iter().filter(|i| i.kind == Kind::UnknownLegacy).collect();
    assert_eq!(unknown.len(), 2);
    assert!(unknown.iter().all(|i| i.state == State::KeptForeign && !i.state.pending()));
    assert!(unknown.iter().any(|i| i.spec["entry"]["weird"] == true));
    assert!(classify("poolSkill").is_none());
}

#[test]
fn the_other_three_ledgers_are_read_and_no_old_file_is_touched() {
    let home = temp_home();
    put(&home, "manifest.json", &full_manifest());
    put(&home, "codex-session-hooks.json", r#"{"command":"/usr/local/bin/tally codex-session-hook","paths":["/h/.codex/hooks.json"]}"#);
    put(&home, "harness/tools/manifest.json", r#"{"schema":1,"phase":"installed","configuration":{},
        "files":[{"path":"/h/.claude/skills/x/SKILL.md","kind":"tools-skill","beforeHash":null,"afterHash":"aa","backup":null},
                 {"path":"/h/.claude/settings.json","kind":"settings","beforeHash":"b1","afterHash":"a1","backup":"/h/bk"}],
        "registrations":[{"provider":"claude","path":"/h/.claude/settings.json","event":"SessionStart","command":"c","definitionHash":"d"},
                         {"provider":"codex","path":"/h/.codex/hooks.json","event":"Stop","command":"c","definitionHash":"d"}]}"#);
    put(&home, "harness/abc/manifest.json", r#"{"schema":1,"phase":"installed"}"#);
    let names = ["manifest.json", "codex-session-hooks.json", "harness/tools/manifest.json", "harness/abc/manifest.json"];
    let before: Vec<_> = names.iter().map(|n| std::fs::read(home.join(".tally").join(n)).unwrap()).collect();
    let found = read_legacy(&env(&home));
    let by = |kind: Kind| found.items.iter().filter(move |i| i.kind == kind).collect::<Vec<_>>();
    let codex = by(Kind::CodexHooks);
    assert_eq!((codex.len(), codex[0].spec["command"].as_str().unwrap().len() > 0), (1, true));
    assert_eq!(codex[0].provider_home.as_deref(), Some("/h/.codex"));
    let files = by(Kind::HarnessFile);
    assert_eq!(files.len(), 2);
    let settings = files.iter().find(|i| i.target.ends_with("settings.json")).unwrap();
    assert_eq!((settings.before_hash.as_deref(), settings.after_hash.as_deref(), settings.backup.as_deref()),
               (Some("b1"), Some("a1"), Some("/h/bk")));
    assert_eq!(settings.spec["registrations"].as_array().unwrap().len(), 1);
    // The codex registration names a file the receipt does not list: kept, not dropped.
    assert!(found.items.iter().any(|i| i.kind == Kind::UnknownLegacy && i.id.contains("Stop")));
    let fourth = found.items.iter().find(|i| i.source.as_ref().unwrap().legacy == "harness/abc/manifest.json").unwrap();
    assert_eq!(fourth.state, State::KeptForeign);
    assert_eq!(fourth.spec["hint"], "tally harness remove");
    let after: Vec<_> = names.iter().map(|n| std::fs::read(home.join(".tally").join(n)).unwrap()).collect();
    assert_eq!(before, after);
}

#[test]
fn a_ledger_that_cannot_be_read_is_reported_not_swallowed() {
    let home = temp_home();
    put(&home, "manifest.json", "{not json");
    put(&home, "codex-session-hooks.json", r#"{"command":1}"#);
    let found = read_legacy(&env(&home));
    assert_eq!(found.unreadable, ["manifest.json", "codex-session-hooks.json"]);
    assert!(found.items.is_empty());
}

#[test]
fn import_is_idempotent_and_never_resets_progress() {
    let home = temp_home();
    let e = env(&home);
    put(&home, "manifest.json", &full_manifest());
    let first = import_legacy(&e).unwrap();
    assert!(first.added > 0 && first.already_present == 0);
    let mut receipt = store::load(&e.tally_dir, e.now).unwrap();
    receipt.items[0].state = State::Removed;
    store::save(&store::acquire(&e.tally_dir).unwrap(), &mut receipt).unwrap();
    let second = import_legacy(&e).unwrap();
    assert_eq!((second.added, second.already_present), (0, first.added));
    assert_eq!(store::load(&e.tally_dir, e.now).unwrap().items[0].state, State::Removed);
    let leftovers: Vec<_> = std::fs::read_dir(e.tally_dir.join("integrations")).unwrap().flatten()
        .filter(|f| f.file_name().to_string_lossy().contains("tmp")).collect();
    assert!(leftovers.is_empty(), "temp file left behind");
}

#[cfg(target_os = "macos")]
#[test]
fn projector_drops_finished_keys_keeps_failed_paths_and_leaves_the_rest_alone() {
    let home = temp_home();
    let e = env(&home);
    let old = r#"{"claudeAgentHooks":{"paths":["/a","/b"],"installedAt":"OLD","appVersion":"1"},
        "claudeStatusLine":{"paths":["/s"],"installedAt":"OLD","appVersion":"1"},
        "cliTool":{"paths":["/usr/local/bin/tally"],"installedAt":"OLD","appVersion":"1"},
        "poolSkill":{"paths":["/p"],"installedAt":"OLD","appVersion":"1"}}"#;
    put(&home, "manifest.json", old);
    let mut items = read_legacy(&e).items;
    // Nothing finished yet: nothing to rewrite.
    assert!(project_manifest(old.as_bytes(), &items, e.now, "9.9.9").unwrap().is_none());
    for i in &mut items {
        match i.target.as_str() {
            "/a" | "/s" => i.state = State::Removed,
            "/b" => i.state = State::Failed,
            _ => {}
        }
    }
    let out = project_manifest(old.as_bytes(), &items, e.now, "9.9.9").unwrap().unwrap();
    let doc: serde_json::Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(doc["claudeAgentHooks"]["paths"], serde_json::json!(["/b"]));
    assert_eq!(doc["claudeAgentHooks"]["installedAt"], "2026-12-07T00:00:00Z");
    assert_eq!(doc["claudeAgentHooks"]["appVersion"], "9.9.9");
    assert!(doc.get("claudeStatusLine").is_none(), "finished key is dropped");
    assert_eq!(doc["cliTool"]["installedAt"], "OLD", "unchanged key keeps its stamp");
    assert_eq!(doc["poolSkill"]["installedAt"], "OLD", "unknown key untouched");
}

/// Albert's real manifest still carries the four keys the prompt commands had before the rename.
#[cfg(target_os = "macos")]
#[test]
fn former_prompt_command_keys_import_and_project_like_their_successors() {
    let home = temp_home();
    let e = env(&home);
    let entry = |p: &str| format!(r#"{{"paths":["{p}"],"installedAt":"OLD","appVersion":"1"}}"#);
    let old = format!(
        r#"{{"claudeModelCommand":{},"claudeSwitchCommand":{},"claudeModelHook":{},"claudeSwitchHook":{},"poolSkill":{}}}"#,
        entry("/h/.claude/commands/tally-model.md"), entry("/h/.claude/commands/tally-switch.md"),
        entry("/h/.claude/settings.json"), entry("/h/.claude2/settings.json"), entry("/h/pool"));
    put(&home, "manifest.json", &old);
    let found = read_legacy(&e);
    assert_eq!(found.unknown_keys, ["poolSkill"], "only the paid-edition key stays unknown");
    for (key, kind) in [("claudeModelCommand", Kind::PromptCommand), ("claudeSwitchCommand", Kind::PromptCommand),
                        ("claudeModelHook", Kind::SettingsHook), ("claudeSwitchHook", Kind::SettingsHook)] {
        let mine: Vec<_> = found.items.iter().filter(|i| i.component == key).collect();
        assert_eq!((mine.len(), mine[0].kind, mine[0].state), (1, kind, State::Installed), "{key}");
    }
    assert!(found.items.iter().filter(|i| i.kind == Kind::PromptCommand)
        .all(|i| i.spec["formerNames"].as_array().is_some_and(|n| n.len() == 3)));
    let mut items = found.items;
    for i in items.iter_mut().filter(|i| i.kind != Kind::UnknownLegacy) { i.state = State::Removed }
    let doc: serde_json::Value = serde_json::from_slice(
        &project_manifest(old.as_bytes(), &items, e.now, "9.9.9").unwrap().unwrap()).unwrap();
    assert_eq!(doc.as_object().unwrap().keys().collect::<Vec<_>>(), ["poolSkill"], "the four old keys are dropped");
}

/// Read-only run over a copy of the four ledgers (RM_LEGACY_HOME = a home containing .tally/); prints counts only.
/// `cargo test -p tally_integrations --test receipt -- --ignored --nocapture`
#[test]
#[ignore]
fn real_ledgers_account_for_every_key() {
    let home = PathBuf::from(std::env::var("RM_LEGACY_HOME").expect("RM_LEGACY_HOME"));
    let found = read_legacy(&env(&home));
    assert!(found.unreadable.is_empty(), "{:?}", found.unreadable);
    let doc: serde_json::Value = serde_json::from_slice(&std::fs::read(home.join(".tally/manifest.json")).unwrap()).unwrap();
    for (key, entry) in doc.as_object().unwrap() {
        let paths = entry["paths"].as_array().unwrap().len();
        let items = found.items.iter().filter(|i| i.source.as_ref().unwrap().legacy.split(',')
            .any(|s| s == format!("manifest.json#{key}"))).count();
        let accounted = match classify(key) {
            Some(Class::CodexRef) => items == 0,
            Some(_) => items >= paths.min(1),
            None => found.unknown_keys.contains(key) && items == 1,
        };
        assert!(accounted, "{key}: {paths} paths, {items} items");
    }
    let kinds = |k: Kind| found.items.iter().filter(|i| i.kind == k).count();
    println!("manifest keys={} unknown={:?} items={} codex-hooks={} harness-files={} kept-foreign={}",
        doc.as_object().unwrap().len(), found.unknown_keys, found.items.len(), kinds(Kind::CodexHooks),
        kinds(Kind::HarnessFile), found.items.iter().filter(|i| i.state == State::KeptForeign).count());
}
