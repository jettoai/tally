#![cfg(unix)]
//! The old ledgers are read the way Foundation reads them, and the old `manifest.json` is only
//! ever edited when that is provably safe: a manifest this code cannot read, or cannot tell apart
//! from an ambiguous one, is refused with its bytes untouched; the projection takes out only the
//! paths the receipt says are gone, so a path added after the import stays. Tests that write the
//! manifest are macOS only (the writer's key order is CoreFoundation's, Linux refuses by design).
use std::path::{Path, PathBuf};
use tally_integrations::receipt::legacy::{
    classify, project_manifest, project_manifest_file, read_legacy, replace_if_unchanged, Class, ProjectError, FORMER_KEYS,
    KEYS,
};
use tally_integrations::receipt::schema::{new_uuid, Edition, Item, Kind, State};
use tally_integrations::receipt::{store, Env};

fn temp_home() -> PathBuf {
    let home = std::env::temp_dir().join(format!("rm7d-{}", new_uuid()));
    std::fs::create_dir_all(home.join(".tally/harness/tools")).unwrap();
    home
}

fn env(home: &Path) -> Env {
    Env::new(home.to_path_buf(), "com.jetto.tally", Edition::Free, 1_796_601_600, "9.9.9")
}

fn put(home: &Path, name: &str, bytes: &[u8]) {
    let p = home.join(".tally").join(name);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, bytes).unwrap();
}

fn manifest_path(home: &Path) -> PathBuf {
    home.join(".tally/manifest.json")
}

fn entry(paths: &str) -> String {
    format!(r#"{{"paths":[{paths}],"installedAt":"OLD","appVersion":"1"}}"#)
}

fn utf16(text: &str, be: bool) -> Vec<u8> {
    let mut out = if be { vec![0xFE, 0xFF] } else { vec![0xFF, 0xFE] };
    for u in text.encode_utf16() {
        out.extend(if be { u.to_be_bytes() } else { u.to_le_bytes() });
    }
    out
}

fn utf32be(text: &str) -> Vec<u8> {
    let mut out = vec![0, 0, 0xFE, 0xFF];
    text.chars().for_each(|c| out.extend((c as u32).to_be_bytes()));
    out
}

/// The same text in every encoding Foundation reads that this code follows.
fn encodings(text: &str) -> Vec<(&'static str, Vec<u8>)> {
    let bom: Vec<u8> = [&b"\xEF\xBB\xBF"[..], text.as_bytes()].concat();
    vec![("utf8", text.as_bytes().to_vec()), ("utf8-bom", bom), ("utf16le", utf16(text, false)),
         ("utf16be", utf16(text, true)), ("utf32be", utf32be(text))]
}

fn finish(items: &mut [Item], mark: impl Fn(&Item) -> bool) {
    items.iter_mut().filter(|i| mark(i)).for_each(|i| i.state = State::Removed);
}

#[cfg(target_os = "macos")]
fn doc(bytes: &[u8]) -> serde_json::Value {
    serde_json::from_slice(bytes).unwrap()
}

#[test]
fn the_three_unreadable_swift_cases_are_refused_and_their_bytes_stay() {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/rmparity/fixtures/manifest");
    let mut seen = 0;
    for case in ["unreadable-existing", "unreadable-empty-existing", "unreadable-notobject-existing"] {
        let bytes = std::fs::read(fixtures.join(case).join("existing.json")).unwrap();
        let home = temp_home();
        let e = env(&home);
        put(&home, "manifest.json", &bytes);
        let lock = store::acquire(&e.tally_dir).unwrap();
        // A removed item for the key the case edits, so that refusing is a decision, not abstaining.
        let removed = known_item(&e, "cliTool", "/usr/local/bin/tally", State::Removed);
        let result = project_manifest(&bytes, &[removed.clone()], e.now, "9.9.9");
        assert!(matches!(result, Err(ProjectError::Unreadable)), "{case}: {result:?}");
        assert!(matches!(project_manifest_file(&lock, &e, &[removed]), Err(ProjectError::Unreadable)), "{case}");
        assert_eq!(std::fs::read(manifest_path(&home)).unwrap(), bytes, "{case}: input bytes changed");
        seen += 1;
    }
    assert_eq!(seen, 3);
}

/// An item as the importer makes it for one path of a manifest component.
fn known_item(e: &Env, key: &str, path: &str, state: State) -> Item {
    let home = temp_home();
    let env2 = Env::new(home.clone(), &e.owner, e.edition, e.now, &e.version);
    put(&home, "manifest.json", format!(r#"{{"{key}":{}}}"#, entry(&format!(r#""{path}""#))).as_bytes());
    let mut item = read_legacy(&env2).items.remove(0);
    item.state = state;
    item
}

#[test]
fn a_missing_manifest_is_nothing_to_project_and_stays_missing() {
    let home = temp_home();
    let e = env(&home);
    let lock = store::acquire(&e.tally_dir).unwrap();
    assert!(!project_manifest_file(&lock, &e, &[]).unwrap());
    assert!(!manifest_path(&home).exists());
}

#[test]
fn every_foundation_encoding_is_imported_the_same_and_unreadable_ledgers_are_listed() {
    let text = format!(r#"{{"cliTool":{},"poolSkill":{}}}"#, entry(r#""/h/tally""#), entry(r#""/h/pool""#));
    for (name, bytes) in encodings(&text) {
        let home = temp_home();
        put(&home, "manifest.json", &bytes);
        let found = read_legacy(&env(&home));
        assert!(found.unreadable.is_empty(), "{name}: {:?}", found.unreadable);
        assert_eq!((found.items.len(), found.unknown_keys.as_slice()), (2, ["poolSkill".to_string()].as_slice()), "{name}");
    }
    // A trailing comma is read as Foundation reads it, in an object and in an array.
    let home = temp_home();
    put(&home, "manifest.json", format!(r#"{{"cliTool":{{"paths":["/h/tally",],}},}}"#).as_bytes());
    assert_eq!(read_legacy(&env(&home)).items.len(), 1);
}

/// F14: the four sources, each in a non-UTF-8 encoding, each garbage variant reported by name.
#[test]
fn the_four_ledger_sources_read_through_the_same_reader() {
    let home = temp_home();
    let ledgers = [
        ("manifest.json", format!(r#"{{"cliTool":{}}}"#, entry(r#""/h/tally""#))),
        ("codex-session-hooks.json", r#"{"command":"c","paths":["/h/.codex/hooks.json"]}"#.to_string()),
        ("harness/tools/manifest.json", r#"{"files":[{"path":"/h/f","kind":"k"}],"registrations":[]}"#.to_string()),
        ("harness/abc/manifest.json", r#"{"schema":1,"phase":"installed"}"#.to_string()),
    ];
    for (name, text) in &ledgers {
        put(&home, name, &utf16(text, name.len() % 2 == 0));
    }
    let found = read_legacy(&env(&home));
    assert!(found.unreadable.is_empty(), "{:?}", found.unreadable);
    let kinds: Vec<Kind> = found.items.iter().map(|i| i.kind).collect();
    for kind in [Kind::CliSymlink, Kind::CodexHooks, Kind::HarnessFile, Kind::UnknownLegacy] {
        assert!(kinds.contains(&kind), "{kind:?} missing from {kinds:?}");
    }
    for (name, _) in &ledgers {
        put(&home, name, b"{broken");
    }
    let found = read_legacy(&env(&home));
    let mut names = found.unreadable.clone();
    names.sort();
    assert_eq!(names, ["codex-session-hooks.json", "harness/abc/manifest.json", "harness/tools/manifest.json", "manifest.json"]);
    assert!(found.items.is_empty());
}

/// The component population: every known and every former key, plus one this code does not know.
fn population(extra: bool) -> String {
    let mut parts: Vec<String> = KEYS.iter().chain(FORMER_KEYS).map(|(k, c)| {
        let mut paths = match c {
            Class::Shim(_) => r#""/h/.tally/bin/x","/h/.zshenv""#.to_string(),
            _ => format!(r#""/h/{k}/a""#),
        };
        if extra { paths.push_str(&format!(r#","/new/{k}""#)) }
        format!(r#""{k}":{}"#, entry(&paths))
    }).collect();
    parts.push(format!(r#""poolSkill":{}"#, entry(r#""/h/pool""#)));
    format!("{{{}}}", parts.join(","))
}

#[test]
fn unknown_keys_are_imported_as_kept_foreign_items() {
    let home = temp_home();
    put(&home, "manifest.json", population(false).as_bytes());
    let found = read_legacy(&env(&home));
    assert_eq!(found.unknown_keys, ["poolSkill"]);
    let kept: Vec<_> = found.items.iter().filter(|i| i.kind == Kind::UnknownLegacy).collect();
    assert_eq!((kept.len(), kept[0].state), (1, State::KeptForeign));
}

#[cfg(target_os = "macos")]
#[test]
fn a_path_added_after_the_import_survives_the_projection_for_every_known_and_former_key() {
    let home = temp_home();
    let e = env(&home);
    put(&home, "manifest.json", population(false).as_bytes());
    let mut items = read_legacy(&e).items;
    finish(&mut items, |i| i.kind != Kind::UnknownLegacy);
    // After the import the app records one more path under every key.
    let current = population(true);
    let out = project_manifest(current.as_bytes(), &items, e.now, "9.9.9").unwrap().unwrap();
    let doc = doc(&out);
    for (key, class) in KEYS.iter().chain(FORMER_KEYS) {
        let paths = &doc[*key]["paths"];
        match class {
            // The Codex reference has no items of its own: its entry is not touched.
            Class::CodexRef => assert_eq!(paths.as_array().unwrap().len(), 2, "{key}"),
            _ => assert_eq!(*paths, serde_json::json!([format!("/new/{key}")]), "{key}"),
        }
        assert!(classify(key).is_some());
    }
    assert_eq!(doc["poolSkill"]["paths"], serde_json::json!(["/h/pool"]));
    assert_eq!(doc["poolSkill"]["installedAt"], "OLD");
}

#[cfg(target_os = "macos")]
#[test]
fn only_removed_and_absent_paths_leave_and_the_rest_stays_in_every_encoding() {
    let text = format!(r#"{{"claudeAgentHooks":{},"cliTool":{}}}"#, entry(r#""/a","/b","/c","/d","/e""#), entry(r#""/t""#));
    for (name, bytes) in encodings(&text) {
        let home = temp_home();
        let e = env(&home);
        put(&home, "manifest.json", &bytes);
        let mut items = read_legacy(&e).items;
        for i in &mut items {
            i.state = match i.target.as_str() {
                "/a" => State::Removed,
                "/b" => State::Absent,
                "/c" => State::Failed,
                "/d" => State::KeptForeign,
                _ => i.state,
            };
        }
        let out = project_manifest(&bytes, &items, e.now, "9.9.9").unwrap().unwrap();
        let doc = doc(&out);
        assert_eq!(doc["claudeAgentHooks"]["paths"], serde_json::json!(["/c", "/d", "/e"]), "{name}");
        assert_eq!(doc["cliTool"]["installedAt"], "OLD", "{name}: untouched key rewritten");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn entries_of_an_unknown_shape_and_mixed_paths_are_kept_whole_across_components() {
    let text = r#"{"claudeAgentHooks":{"paths":["/x",7],"installedAt":"OLD","appVersion":"1","extra":{"n":1.50}},
        "claudeSkill":{"paths":"/not-a-list"},"cliCompletion":[1,2],"claudeStatusLine":{"paths":["/s"],"installedAt":"OLD","appVersion":"1"},
        "poolSkill":{"weird":true}}"#;
    let home = temp_home();
    let e = env(&home);
    put(&home, "manifest.json", text.as_bytes());
    let mut items = read_legacy(&e).items;
    finish(&mut items, |_| true);
    let out = project_manifest(text.as_bytes(), &items, e.now, "9.9.9").unwrap().unwrap();
    let (before, after) = (doc(text.as_bytes()), doc(&out));
    for key in ["claudeAgentHooks", "claudeSkill", "cliCompletion", "poolSkill"] {
        assert_eq!(before[key], after[key], "{key} must be kept whole");
    }
    assert!(after.get("claudeStatusLine").is_none(), "the one clean entry is dropped");
}

#[cfg(target_os = "macos")]
#[test]
fn a_path_is_matched_as_written_never_as_an_alias_of_another_spelling() {
    let text = format!(r#"{{"claudeAgentHooks":{}}}"#, entry(r#""/h/x/../a","/h/a""#));
    let home = temp_home();
    let e = env(&home);
    put(&home, "manifest.json", text.as_bytes());
    let mut items = read_legacy(&e).items;
    finish(&mut items, |i| i.target == "/h/a");
    let out = project_manifest(text.as_bytes(), &items, e.now, "9.9.9").unwrap().unwrap();
    assert_eq!(doc(&out)["claudeAgentHooks"]["paths"], serde_json::json!(["/h/x/../a"]));
}

#[test]
fn a_manifest_with_equal_keys_or_a_form_only_foundation_reads_is_refused_unchanged() {
    let removed = known_item(&env(&temp_home()), "cliTool", "/t", State::Removed);
    let cases = [
        ("duplicate", format!(r#"{{"cliTool":{},"cliTool":{}}}"#, entry(r#""/t""#), entry(r#""/u""#))),
        ("equivalent", format!("{{\"caf\u{e9}\":1,\"cafe\u{301}\":2,\"cliTool\":{}}}", entry(r#""/t""#))),
        ("nested", format!(r#"{{"cliTool":{{"paths":["/t"],"paths":[]}}}}"#)),
        ("trailing-comma", format!(r#"{{"cliTool":{},}}"#, entry(r#""/t""#))),
    ];
    for (name, text) in cases {
        let home = temp_home();
        let e = env(&home);
        put(&home, "manifest.json", text.as_bytes());
        let lock = store::acquire(&e.tally_dir).unwrap();
        let result = project_manifest_file(&lock, &e, std::slice::from_ref(&removed));
        assert!(matches!(result, Err(ProjectError::Ambiguous)), "{name}: {result:?}");
        assert_eq!(std::fs::read(manifest_path(&home)).unwrap(), text.as_bytes(), "{name}: bytes changed");
    }
}

#[test]
fn a_source_that_changed_after_it_was_read_is_not_overwritten() {
    let home = temp_home();
    let path = manifest_path(&home);
    put(&home, "manifest.json", b"{\"a\":1}");
    let read = std::fs::read(&path).unwrap();
    put(&home, "manifest.json", b"{\"a\":1,\"b\":2}");
    let result = replace_if_unchanged(&path, &read, b"{}");
    assert!(matches!(result, Err(ProjectError::SourceChanged)), "{result:?}");
    assert_eq!(std::fs::read(&path).unwrap(), b"{\"a\":1,\"b\":2}");
    let leftovers = std::fs::read_dir(home.join(".tally")).unwrap().flatten()
        .filter(|f| f.file_name().to_string_lossy().contains("tmp")).count();
    assert_eq!(leftovers, 0, "temp file left behind");
    let now = std::fs::read(&path).unwrap();
    replace_if_unchanged(&path, &now, b"{}").unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), b"{}");
}
