// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, Fixture, Out};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

type Receipts = BTreeMap<PathBuf, Value>;

fn tools(f: &Fixture, verb: &str) -> Out {
    f.run_json(&["probe-tools", verb], &json!({
        "claudeHomes": [p(&f.source)], "codexHomes": [p(&f.target)],
        "skillsRoot": p(&f.skills), "stateRoot": p(&f.state)}), 0)
}

fn refresh(f: &Fixture) -> Out {
    f.run_cli(&["probe-skill-update", p(&f.state)], 0)
}

fn read_json(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

/// Every `state/<dir>/manifest.json`, parsed (Python `state.glob("*/manifest.json")`).
fn receipts(f: &Fixture) -> Receipts {
    let Ok(entries) = fs::read_dir(&f.state) else { return Receipts::new() };
    entries.map(|entry| entry.unwrap().path().join("manifest.json")).filter(|path| path.is_file())
        .map(|path| { let receipt = read_json(&path); (path, receipt) }).collect()
}

fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Rewinds every skill file and its receipt rows to a shipped older text. Returns the rewound paths and the
/// current product text they held before.
fn downgrade(f: &Fixture, fixture: &str) -> (BTreeSet<PathBuf>, Vec<u8>) {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/harness/fixtures");
    let old = fs::read(dir.join(fixture)).unwrap();
    let old_hash = sha256(&old);
    let (mut paths, mut current) = (BTreeSet::new(), Vec::new());
    for (receipt_path, mut receipt) in receipts(f) {
        for index in 0..receipt["files"].as_array().unwrap().len() {
            let row = &mut receipt["files"][index];
            if row["kind"] != "tools-skill" && row["kind"] != "shared-skill" {
                continue;
            }
            let path = PathBuf::from(row["path"].as_str().unwrap());
            if !paths.contains(&path) {
                current = fs::read(&path).unwrap();
            }
            paths.insert(path);
            let previous = row["afterHash"].as_str().unwrap().to_string();
            row["afterHash"] = json!(old_hash);
            if let Some(observations) = receipt.get_mut("observations").and_then(Value::as_object_mut) {
                for value in observations.values_mut() {
                    *value = json!(value.as_str().unwrap().replace(&previous, &old_hash));
                }
            }
        }
        f.write_json(&receipt_path, &receipt);
    }
    for path in &paths {
        fs::write(path, &old).unwrap();
    }
    assert_ne!(old, current);
    (paths, current)
}

fn joined(value: &Value) -> String {
    value.as_array().unwrap().iter().map(|item| item.as_str().unwrap()).collect::<Vec<_>>().join("\n")
}

fn path_set(paths: &BTreeSet<PathBuf>) -> BTreeSet<String> {
    paths.iter().map(|path| p(path).to_string()).collect()
}

fn string_set(value: &Value) -> BTreeSet<String> {
    value.as_array().unwrap().iter().map(|item| item.as_str().unwrap().to_string()).collect()
}

fn nothing() -> Value {
    json!({"updated": [], "errors": []})
}

fn skill(root: &Path) -> PathBuf {
    root.join("skills/tally-harness/SKILL.md")
}

/// The skill as installed under the shared skills root (Codex side).
fn shared(f: &Fixture) -> PathBuf {
    f.skills.join("tally-harness/SKILL.md")
}

fn append(path: &Path, text: &str) {
    let mut content = fs::read_to_string(path).unwrap();
    content.push_str(text);
    fs::write(path, content).unwrap();
}

fn hold_lock(path: &Path) -> fs::File {
    let file = fs::File::create(path).unwrap();
    assert_eq!(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    file
}

fn option_args<'a>(head: &[&'a str], options: &'a [String]) -> Vec<&'a str> {
    let mut args = head.to_vec();
    args.extend(options.iter().map(String::as_str));
    args
}

#[test]
fn shared_user_and_project_owners_refresh_once_and_remove_cleanly() {
    let mut f = Fixture::new();
    tools(&f, "install");
    f.install();
    let user_options = f.options.clone();
    let other = f.root.join("codex2");
    fs::create_dir(&other).unwrap();
    let mut second = f.options.clone();
    let at = second.iter().position(|option| option == "--target-home").unwrap();
    second[at + 1] = p(&other).to_string();
    f.run_cli(&option_args(&["harness", "install"], &second), 0);
    let mut project_options = f.options.clone();
    project_options[1] = "project".into();
    project_options.extend(["--project".into(), p(&f.project).into(), "--confirm-git-visible".into()]);
    f.write_json(&f.project.join(".claude/settings.json"), &json!({"hooks": {}}));
    assert!(Command::new("git").args(["init", "-q", p(&f.project)]).status().unwrap().success());
    f.run_cli(&option_args(&["harness", "install"], &project_options), 0);
    let (paths, current) = downgrade(&f, "skill-57ce816.md");
    let before = receipts(&f);
    let result = refresh(&f);
    assert_eq!(result["errors"], json!([]));
    assert_eq!(string_set(&result["updated"]), path_set(&paths));
    assert_eq!(result["updated"].as_array().unwrap().len(), 3);
    let new_hash = sha256(&current);
    for (path, receipt) in receipts(&f) {
        for (index, row) in receipt["files"].as_array().unwrap().iter().enumerate() {
            let original = &before[&path]["files"][index];
            assert_eq!(row["backup"], original["backup"]);
            assert_eq!(row["beforeHash"], original["beforeHash"]);
            if row["kind"] == "tools-skill" || row["kind"] == "shared-skill" {
                assert_eq!(row["afterHash"], new_hash.as_str());
                assert_eq!(fs::read(row["path"].as_str().unwrap()).unwrap(), current);
            }
        }
    }
    assert_eq!(f.harness("status", &[], 0)["state"], "installed");
    assert_eq!(*refresh(&f).json(), nothing());
    f.run_cli(&option_args(&["harness", "remove"], &second), 0);
    f.run_cli(&option_args(&["harness", "remove"], &project_options[..project_options.len() - 1]), 0);
    tools(&f, "remove");
    assert!(shared(&f).exists());
    f.run_cli(&option_args(&["harness", "remove"], &user_options), 0);
    assert!(paths.iter().all(|path| !path.exists()));
}

#[test]
fn previous_release_refresh_and_user_edit_protection() {
    let f = Fixture::new();
    tools(&f, "install");
    let (paths, _) = downgrade(&f, "skill-before-ty.md");
    let modified = skill(&f.source);
    append(&modified, "User changes\n");
    let before = fs::read(&modified).unwrap();
    let result = refresh(&f);
    assert_eq!(fs::read(&modified).unwrap(), before);
    assert!(joined(&result["errors"]).contains("Modified skill was preserved"));
    let untouched: BTreeSet<PathBuf> = paths.iter().filter(|path| **path != modified).cloned().collect();
    assert_eq!(string_set(&result["updated"]), path_set(&untouched));
    let updated = fs::read_to_string(untouched.iter().next().unwrap()).unwrap();
    assert!(updated.contains("ty msg t7 --dry-run"));
    assert!(updated.contains("Never fall back to terminal"));
    assert!(updated.contains("Astral"));
}

#[test]
fn modified_missing_and_unowned_files_remain_untouched() {
    let f = Fixture::new();
    tools(&f, "install");
    downgrade(&f, "skill-57ce816.md");
    let modified = skill(&f.source);
    append(&modified, "User changes\n");
    let missing = shared(&f);
    fs::remove_file(&missing).unwrap();
    let unowned = f.project.join(".agents/skills/tally-harness/SKILL.md");
    f.write(&unowned, "User-owned skill\n");
    let before = (fs::read(&modified).unwrap(), fs::read(&unowned).unwrap(), receipts(&f));
    let result = refresh(&f);
    assert_eq!(result["updated"], json!([]));
    assert!(joined(&result["errors"]).contains("Modified skill was preserved"));
    assert!(!missing.exists());
    assert_eq!((fs::read(&modified).unwrap(), fs::read(&unowned).unwrap(), receipts(&f)), before);
}

#[test]
fn source_hook_and_mode_drift_survive_skill_refresh() {
    let mut f = Fixture::new();
    f.hook_source();
    tools(&f, "install");
    f.install();
    downgrade(&f, "skill-57ce816.md");
    let hook = f.source.join("hooks/gate.sh");
    fs::write(&hook, "echo changed\n").unwrap();
    let adapted = shared(&f);
    fs::set_permissions(&adapted, fs::Permissions::from_mode(0o644)).unwrap();
    let rules = f.source.join("CLAUDE.md");
    f.write(&rules, "Changed source rules\n");
    let before = receipts(&f)[&f.manifest_path]["observations"].clone();
    assert_eq!(refresh(&f)["errors"], json!([]));
    let after = receipts(&f)[&f.manifest_path]["observations"].clone();
    assert_eq!(after[p(&hook)], before[p(&hook)]);
    assert_eq!(after[p(&rules)], before[p(&rules)]);
    let changes = Out::Json(f.harness("status", &[], 0)["changes"].clone());
    assert!(changes.contains(p(&hook)));
    assert!(changes.contains(p(&rules)));
    assert!(changes.contains(p(&adapted)));
    assert!(!changes.contains(p(&skill(&f.source))));
}

#[test]
fn interrupted_file_write_repairs_all_receipts_and_observations() {
    let mut f = Fixture::new();
    tools(&f, "install");
    f.install();
    let (paths, current) = downgrade(&f, "skill-57ce816.md");
    for path in &paths {
        fs::write(path, &current).unwrap();
    }
    assert_eq!(*refresh(&f).json(), nothing());
    assert_eq!(f.harness("status", &[], 0)["state"], "installed");
    tools(&f, "remove");
    f.harness("remove", &[], 0);
    assert!(paths.iter().all(|path| !path.exists()));
}

/// Puts a directory back to 0700 when dropped, as Python's `finally` did, so a failed assertion cannot strand it.
struct Writable(PathBuf);

impl Drop for Writable {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o700));
    }
}

#[test]
fn failed_receipt_write_can_retry_without_losing_the_old_hash() {
    let mut f = Fixture::new();
    tools(&f, "install");
    f.install();
    let (paths, current) = downgrade(&f, "skill-57ce816.md");
    // A directory can be read while refusing the temporary file for atomic rename.
    let folder = f.manifest_path.parent().unwrap().to_path_buf();
    {
        let _restore = Writable(folder.clone());
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o500)).unwrap();
        let result = refresh(&f);
        assert!(!result["errors"].as_array().unwrap().is_empty());
        assert!(paths.iter().any(|path| fs::read(path).unwrap() == current));
    }
    assert_eq!(refresh(&f)["errors"], json!([]));
    assert_eq!(f.harness("status", &[], 0)["state"], "installed");
    tools(&f, "remove");
    f.harness("remove", &[], 0);
}

#[test]
fn symlink_and_unreadable_skill_preserved_while_independent_skill_updates() {
    let f = Fixture::new();
    for shape in ["symlink", "unreadable", "parent-link"] {
        tools(&f, "install");
        downgrade(&f, "skill-57ce816.md");
        let path = skill(&f.source);
        let original = fs::read(&path).unwrap();
        let moved = f.root.join("saved");
        match shape {
            "symlink" => {
                fs::rename(&path, &moved).unwrap();
                symlink(&moved, &path).unwrap();
            }
            "parent-link" => {
                fs::rename(path.parent().unwrap(), &moved).unwrap();
                symlink(&moved, path.parent().unwrap()).unwrap();
            }
            _ => fs::set_permissions(&path, fs::Permissions::from_mode(0o000)).unwrap(),
        }
        let result = refresh(&f);
        assert!(!result["errors"].as_array().unwrap().is_empty(), "shape={shape}");
        assert_eq!(result["updated"], json!([p(&shared(&f))]), "shape={shape}");
        match shape {
            "symlink" => {
                assert!(path.is_symlink(), "shape={shape}");
                fs::remove_file(&path).unwrap();
                fs::rename(&moved, &path).unwrap();
            }
            "parent-link" => {
                let parent = path.parent().unwrap();
                assert!(parent.is_symlink(), "shape={shape}");
                fs::remove_file(parent).unwrap();
                fs::rename(&moved, parent).unwrap();
            }
            _ => fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap(),
        }
        assert_eq!(fs::read(&path).unwrap(), original, "shape={shape}");
        refresh(&f);
        tools(&f, "remove");
    }
}

#[test]
fn held_lock_and_uninstalled_state_write_no_skills() {
    let f = Fixture::new();
    assert_eq!(*refresh(&f).json(), nothing());
    assert!(!f.state.exists());
    tools(&f, "install");
    let (paths, _) = downgrade(&f, "skill-57ce816.md");
    let snapshot = || -> Vec<(PathBuf, Vec<u8>)> { paths.iter().map(|path| (path.clone(), fs::read(path).unwrap())).collect() };
    let before = snapshot();
    {
        let _lock = hold_lock(&f.state.join(".lock"));
        assert!(joined(&refresh(&f)["errors"]).contains("Another Tally operation"));
    }
    assert_eq!(snapshot(), before);
}

#[test]
fn partial_owner_receipt_save_repairs_remaining_owners() {
    let mut f = Fixture::new();
    tools(&f, "install");
    f.install();
    downgrade(&f, "skill-57ce816.md");
    let old_adapter = fs::read(&f.manifest_path).unwrap();
    assert_eq!(refresh(&f)["errors"], json!([]));
    // File and tools receipt survived a crash, while the adapter receipt did not.
    fs::write(&f.manifest_path, old_adapter).unwrap();
    assert_eq!(*refresh(&f).json(), nothing());
    assert_eq!(f.harness("status", &[], 0)["state"], "installed");
    tools(&f, "remove");
    f.harness("remove", &[], 0);
}

#[test]
fn incomplete_owner_blocks_only_its_shared_skill() {
    let mut f = Fixture::new();
    tools(&f, "install");
    f.install();
    downgrade(&f, "skill-57ce816.md");
    let mut receipt = read_json(&f.manifest_path);
    receipt["phase"] = json!("removing");
    f.write_json(&f.manifest_path, &receipt);
    let shared = shared(&f);
    let before = fs::read(&shared).unwrap();
    let result = refresh(&f);
    assert!(joined(&result["errors"]).contains("incomplete installation"));
    assert_eq!(result["updated"], json!([p(&skill(&f.source))]));
    assert_eq!(fs::read(&shared).unwrap(), before);
}
