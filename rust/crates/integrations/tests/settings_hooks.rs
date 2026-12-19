#![cfg(unix)]
//! Properties of the settings.json removals that do not need the Swift oracle. Byte parity with the
//! real Swift functions is tests/run-rmparity-tests.sh (settings mode).
use std::path::{Path, PathBuf};
use tally_integrations::ops::pass_over_files::removal_pass;
use tally_integrations::ops::settings_hooks::{may_carry, remove, ErrorKind, HookSpec};
use tally_integrations::ops::status_line;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-settings-hooks-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

const NOTE: &str = "/usr/local/bin/tally hook-notify claude";
const SL: &str = "/usr/local/bin/tally statusline claude";

fn write(path: &Path, text: &str) {
    std::fs::write(path, text).unwrap();
}

#[test]
fn removes_only_our_hook_and_keeps_the_file_layout() {
    let dir = scratch("shared");
    let file = dir.join("settings.json");
    let before = format!(
        "{{\n    \"b\": 1,\n    \"hooks\": {{\n        \"Notification\": [\n            {{\"matcher\": \"x\", \"hooks\": [{{\"command\": \"mine.sh\"}}, {{\"command\": \"{NOTE}\"}}]}}\n        ]\n    }},\n    \"a\": 2.50\n}}\n"
    );
    write(&file, &before);
    assert_eq!(remove(&file, HookSpec::Notification), Ok(true));
    let after = std::fs::read_to_string(&file).unwrap();
    assert!(after.contains("mine.sh") && !after.contains("hook-notify") && after.contains("2.50"), "{after}");
    assert!(after.starts_with("{\n    \"b\": 1,\n    \"hooks\""), "{after}");
    assert_eq!(remove(&file, HookSpec::Notification), Ok(false));
}

#[test]
fn clears_every_container_ours_leaves_empty() {
    let dir = scratch("clear");
    let file = dir.join("settings.json");
    write(&file, &format!("{{\"model\":\"m\",\"hooks\":{{\"Notification\":[{{\"hooks\":[{{\"command\":\"{NOTE}\"}}]}}]}}}}\n"));
    assert_eq!(remove(&file, HookSpec::Notification), Ok(true));
    // The root changed, so it is re-laid out with the file's indent unit (two spaces for a one-line file).
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "{\n  \"model\": \"m\"\n}\n");
}

#[test]
fn leaves_a_symlinked_settings_file_a_symlink() {
    let dir = scratch("link");
    let real = dir.join("real.json");
    let link = dir.join("link.json");
    write(&real, &format!("{{\"hooks\":{{\"Notification\":[{{\"hooks\":[{{\"command\":\"{NOTE}\"}}]}}]}}}}\n"));
    std::os::unix::fs::symlink("real.json", &link).unwrap();
    assert_eq!(remove(&link, HookSpec::Notification), Ok(true));
    assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
    assert_eq!(std::fs::read_to_string(&real).unwrap(), "{}\n");
}

#[test]
fn a_file_that_does_not_parse_is_left_alone_and_reported() {
    let dir = scratch("bad");
    let file = dir.join("settings.json");
    write(&file, "{\"hooks\": [,]}");
    assert_eq!(remove(&file, HookSpec::Agent), Err(ErrorKind::Unreadable));
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "{\"hooks\": [,]}");
    let spec = HookSpec::Agent;
    let pass = removal_pass(&[dir.join("missing.json"), file.clone()], &|f| may_carry(f, spec), &|f| remove(f, spec).map(|_| ()), ErrorKind::Incomplete);
    assert_eq!(pass.remembered, Some(vec![file.to_string_lossy().into_owned()]));
    assert_eq!(pass.failure, Some(ErrorKind::Unreadable));
}

#[test]
fn status_line_restores_the_wrapped_command() {
    let dir = scratch("statusline");
    let file = dir.join("settings.json");
    // "echo hi" in base64
    write(&file, &format!("{{\"statusLine\":{{\"type\":\"command\",\"command\":\"{SL} --wrap ZWNobyBoaQ== 2>/dev/null\"}}}}\n"));
    assert_eq!(status_line::remove(&file, SL), Ok(true));
    assert_eq!(
        std::fs::read_to_string(&file).unwrap(),
        "{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"echo hi\"\n  }\n}\n"
    );
    // A padding shape Foundation decodes erratically is refused, not guessed.
    write(&file, &format!("{{\"statusLine\":{{\"command\":\"{SL} --wrap YQ=\"}}}}\n"));
    assert_eq!(status_line::remove(&file, SL), Err(ErrorKind::Unsupported));
}

#[test]
fn a_path_that_stays_owed_without_a_failure_is_kept_and_reported() {
    // `removalPass` decides the receipt by `owes`, not by whether the remover threw: a remover that
    // quietly does nothing leaves the path in the receipt, with the generic failure.
    let dir = scratch("owed");
    let file = dir.join("settings.json");
    write(&file, r#"{"hooks":{"Notification":[{"hooks":[{"type":"command","command":"/x/tally hook-notify claude"}]}]}}"#);
    let spec = HookSpec::Notification;
    assert!(may_carry(&file, spec));
    let pass = removal_pass(&[file.clone()], &|f| may_carry(f, spec), &|_| Ok(()), ErrorKind::Incomplete);
    assert_eq!(pass.remembered, Some(vec![file.to_string_lossy().into_owned()]));
    assert_eq!(pass.failure, Some(ErrorKind::Incomplete));
    // And one the remover cleared is forgotten.
    remove(&file, spec).unwrap();
    let pass = removal_pass(&[file.clone()], &|f| may_carry(f, spec), &|f| remove(f, spec).map(|_| ()), ErrorKind::Incomplete);
    assert_eq!((pass.remembered, pass.failure), (None, None));
}
