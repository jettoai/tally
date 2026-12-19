//! User-configured event hooks. No shell or inherited environment is used.
use serde::Deserialize;
use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub const EVENTS: &[&str] = &[
    "wait.opened",
    "wait.updated",
    "wait.resolved",
    "session.ended",
    "account.low",
    "session.relaunched",
    "account.switched",
    "session.relaunch-refused",
    "provider.exhausted",
];

/// The relaunch reasons Tally logs in handoff.log (`handoffReason`, TallyCLI/SupervisorRuntime.swift),
/// accepted as `reason` on the relaunch events; `pin-cleared-` in front of one is also accepted.
const RELAUNCH_REASONS: &[&str] = &[
    "manual-switch",
    "cap-handoff",
    "auto-select",
    "cap-fallback",
    "follow",
    "self-update",
    "herdr-recheck",
    "degraded",
    "fallback",
    "reload",
    "safeguard",
    "model",
    "pin",
    "window-repick",
    "turn-boundary",
    "clear-boundary",
];

fn relaunch_reason(v: &str) -> bool {
    RELAUNCH_REASONS.contains(&v.strip_prefix("pin-cleared-").unwrap_or(v))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    hooks: Vec<Hook>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hook {
    on: String,
    run: String,
    provider: Option<String>,
}

fn owned_file(path: &Path, uid: u32, executable: bool) -> Result<(), String> {
    let m = fs::symlink_metadata(path).map_err(|e| format!("{}: {e}", path.display()))?;
    if !m.file_type().is_file()
        || m.uid() != uid
        || m.mode() & 0o022 != 0
        || (executable && m.permissions().mode() & 0o111 == 0)
    {
        return Err(format!("insecure file: {}", path.display()));
    }
    let mut dir = path
        .parent()
        .ok_or("missing parent directory")?
        .to_path_buf();
    loop {
        let m = fs::metadata(&dir).map_err(|e| e.to_string())?;
        if !m.is_dir()
            || (m.uid() != uid && m.uid() != 0)
            || (m.mode() & 0o022 != 0 && !(m.uid() == 0 && m.mode() & 0o1000 != 0))
        {
            return Err(format!("insecure parent directory: {}", dir.display()));
        }
        if !dir.pop() {
            break;
        }
    }
    Ok(())
}
fn path_for(home: &Path, run: &str) -> Result<PathBuf, String> {
    let path = if let Some(s) = run.strip_prefix("~/") {
        home.join(s)
    } else {
        PathBuf::from(run)
    };
    if !path.is_absolute()
        || path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err("hook path must be absolute or start with ~/".into());
    }
    Ok(path)
}
fn load(home: &Path) -> Result<Vec<Hook>, String> {
    let path = home.join(".tally/hooks.json");
    unsafe extern "C" {
        fn geteuid() -> u32;
    }
    // SAFETY: geteuid takes no arguments and has no preconditions.
    let uid = unsafe { geteuid() };
    if !home.is_absolute() || fs::metadata(home).map_err(|e| e.to_string())?.uid() != uid {
        return Err("expected a home directory owned by the current user".into());
    }
    if !path.exists()
        && fs::symlink_metadata(&path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
    {
        return Ok(vec![]);
    }
    let dir = home.join(".tally");
    let meta = fs::symlink_metadata(&dir).map_err(|e| e.to_string())?;
    if !meta.file_type().is_dir() || meta.uid() != uid || meta.mode() & 0o022 != 0 {
        return Err("insecure hook config directory".into());
    }
    owned_file(&path, uid, false)?;
    let bytes = fs::read(&path).map_err(|e| e.to_string())?;
    if bytes.len() > 65536 {
        return Err("hook config too large".into());
    }
    let config: Config = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    if config.hooks.len() > 32 {
        return Err("too many hooks".into());
    }
    for hook in &config.hooks {
        if !EVENTS.contains(&hook.on.as_str())
            || hook
                .provider
                .as_deref()
                .is_some_and(|p| p != "claude" && p != "codex")
        {
            return Err("invalid event or provider".into());
        }
        owned_file(&path_for(home, &hook.run)?, uid, true)?;
    }
    Ok(config.hooks)
}
pub fn check(home: &Path) -> Result<usize, String> {
    Ok(load(home)?.len())
}
pub fn list(home: &Path) -> Result<Vec<String>, String> {
    Ok(load(home)?
        .into_iter()
        .map(|h| {
            format!(
                "{} {}{}",
                h.on,
                h.run,
                h.provider
                    .map(|p| format!(" provider={p}"))
                    .unwrap_or_default()
            )
        })
        .collect())
}
/// Dispatch best-effort; configuration and hook failures never affect the caller.
pub fn dispatch(home: &Path, kind: &str, fields: BTreeMap<String, String>) {
    let _ = dispatch_checked(home, kind, fields);
}
pub fn dispatch_checked(
    home: &Path,
    kind: &str,
    fields: BTreeMap<String, String>,
) -> Result<usize, String> {
    dispatch_inner(home, kind, fields, false)
}
pub fn dispatch_test(
    home: &Path,
    kind: &str,
    fields: BTreeMap<String, String>,
) -> Result<usize, String> {
    dispatch_inner(home, kind, fields, true)
}
fn dispatch_inner(
    home: &Path,
    kind: &str,
    fields: BTreeMap<String, String>,
    test: bool,
) -> Result<usize, String> {
    if std::env::var_os("TALLY_HOOK_ACTIVE").is_some() {
        return Ok(0);
    }
    if !EVENTS.contains(&kind) {
        return Err("unknown event".into());
    }
    let hooks = load(home)?;
    let mut safe = BTreeMap::new();
    if let Some(p) = fields
        .get("provider")
        .filter(|p| *p == "claude" || *p == "codex")
    {
        safe.insert("provider", p.clone());
    }
    if let Some(n) = fields
        .get("remaining_percent")
        .and_then(|n| n.parse::<u8>().ok())
        .filter(|n| *n <= 100)
    {
        safe.insert("remaining_percent", n.to_string());
    }
    for key in [
        "account_id",
        "request_id",
        "event_id",
        "cycle",
        "window",
        "action",
        "state",
        "kind",
        "from_account_id",
        "to_account_id",
    ] {
        if let Some(v) = fields.get(key).filter(|v| {
            !v.is_empty()
                && v.len() <= 80
                && v.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.:".contains(&b))
        }) {
            safe.insert(key, v.clone());
        }
    }
    for key in ["session", "child_pid"] {
        if let Some(v) = fields
            .get(key)
            .filter(|v| !v.is_empty() && v.len() <= 10 && v.bytes().all(|b| b.is_ascii_digit()))
        {
            safe.insert(key, v.clone());
        }
    }
    if let Some(v) = fields.get("resumed").filter(|v| *v == "true" || *v == "false") {
        safe.insert("resumed", v.clone());
    }
    if let Some(v) = fields
        .get("fresh_reason")
        .filter(|v| ["clear", "second-head", "no-conversation"].contains(&v.as_str()))
    {
        safe.insert("fresh_reason", v.clone());
    }
    if let Some(v) = fields
        .get("threshold")
        .and_then(|v| v.parse::<u8>().ok())
        .filter(|n| *n <= 100)
    {
        safe.insert("threshold", v.to_string());
    }
    let relaunch_kind = ["session.relaunched", "account.switched", "session.relaunch-refused"].contains(&kind);
    if let Some(v) = fields.get("reason").filter(|v| {
        [
            "exhausted",
            "low",
            "failed",
            "refused",
            "completed",
            "cancelled",
            "timeout",
            "unknown",
        ]
        .contains(&v.as_str())
            || (relaunch_kind && relaunch_reason(v))
    }) {
        safe.insert("reason", v.clone());
    }
    if !test
        && kind == "account.low"
        && hooks.iter().any(|h| {
            h.on == kind
                && h.provider
                    .as_ref()
                    .is_none_or(|p| safe.get("provider") == Some(p))
        })
        && !crate::automation_cycle::claim(home, &fields).map_err(|e| e.to_string())?
    {
        return Ok(0);
    }
    let mut payload =
        serde_json::to_vec(&serde_json::json!({"version":1,"test":test,"kind":kind,"fields":safe}))
            .map_err(|e| e.to_string())?;
    payload.push(b'\n');
    let mut count = 0;
    let mut failed = false;
    for hook in hooks.iter().filter(|h| {
        h.on == kind
            && h.provider
                .as_ref()
                .is_none_or(|p| safe.get("provider") == Some(p))
    }) {
        let path = path_for(home, &hook.run)?;
        let result = (|| -> Result<(), String> {
            let mut child = Command::new(path)
                .env_clear()
                .env("HOME", home)
                .env("PATH", "/usr/bin:/bin")
                .env("TALLY_HOOK_ACTIVE", "1")
                .current_dir(home)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| e.to_string())?;
            if let Some(mut input) = child.stdin.take() {
                let _ = input.write_all(&payload);
            }
            let start = Instant::now();
            loop {
                match child.try_wait() {
                    Ok(Some(status)) => {
                        return if status.success() {
                            Ok(())
                        } else {
                            Err("hook failed".into())
                        }
                    }
                    Ok(None) if start.elapsed() < Duration::from_secs(3) => {
                        thread::sleep(Duration::from_millis(20))
                    }
                    _ => {
                        let _ = child.kill();
                        let _ = child.wait();
                        return Err("hook timed out or could not be waited".into());
                    }
                }
            }
        })();
        count += 1;
        if result.is_err() {
            failed = true;
        }
    }
    if failed {
        Err("one or more hooks failed".into())
    } else {
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    fn setup() -> PathBuf {
        let p = std::env::temp_dir().join(format!(
            "tally-hook-test-{}-{:?}",
            std::process::id(),
            thread::current().id()
        ));
        fs::create_dir_all(p.join(".tally")).unwrap();
        p
    }
    #[test]
    fn disabled_and_invalid_config() {
        let home = setup();
        assert_eq!(check(&home).unwrap(), 0);
        let path = home.join(".tally/hooks.json");
        fs::write(&path, "not json").unwrap();
        assert!(check(&home).is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(check(&home).unwrap_err().contains("insecure"));
        fs::remove_dir_all(home).unwrap();
    }
    #[test]
    fn dispatch_filters_fields_and_environment() {
        let home = setup();
        let script = home.join("hook");
        let output = home.join("output");
        fs::write(
            &script,
            format!("#!/bin/sh\ncat > '{}'\n", output.display()),
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(
            home.join(".tally/hooks.json"),
            r#"{"hooks":[{"on":"account.low","run":"~/hook","provider":"claude"}]}"#,
        )
        .unwrap();
        let fields = BTreeMap::from([
            ("provider".into(), "claude".into()),
            ("remaining_percent".into(), "10".into()),
            ("secret".into(), "not allowed".into()),
        ]);
        assert_eq!(dispatch_checked(&home, "account.low", fields).unwrap(), 1);
        let v: serde_json::Value = serde_json::from_slice(&fs::read(output).unwrap()).unwrap();
        assert_eq!(v["fields"]["remaining_percent"], "10");
        assert!(v["fields"].get("secret").is_none());
        assert_eq!(
            dispatch_checked(&home, "unknown", BTreeMap::new()).unwrap_err(),
            "unknown event"
        );
        fs::remove_dir_all(home).unwrap();
    }
    fn relaunch_hook(home: &Path, event: &str) -> PathBuf {
        let (script, output) = (home.join("hook"), home.join("output"));
        fs::write(&script, format!("#!/bin/sh\ncat > '{}'\n", output.display())).unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(
            home.join(".tally/hooks.json"),
            format!(r#"{{"hooks":[{{"on":"{event}","run":"~/hook"}}]}}"#),
        )
        .unwrap();
        output
    }
    fn fields(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }
    #[test]
    fn relaunch_fields_pass_the_allowlist() {
        let home = setup();
        let output = relaunch_hook(&home, "session.relaunched");
        let all = [
            ("provider", "claude"),
            ("session", "8974"),
            ("account_id", "FP"),
            ("state", "spawned"),
            ("child_pid", "91234"),
            ("from_account_id", "AM"),
            ("to_account_id", "FP"),
            ("reason", "pin-cleared-cap-handoff"),
            ("resumed", "false"),
            ("fresh_reason", "second-head"),
            ("secret", "not allowed"),
        ];
        assert_eq!(dispatch_checked(&home, "session.relaunched", fields(&all)).unwrap(), 1);
        let v: serde_json::Value = serde_json::from_slice(&fs::read(&output).unwrap()).unwrap();
        for (k, want) in all.iter().filter(|(k, _)| *k != "secret") {
            assert_eq!(v["fields"][*k], *want, "{k}");
        }
        assert!(v["fields"].get("secret").is_none());
        // Values outside each field's domain are dropped one by one, the rest still arrive.
        let bad = [
            ("provider", "claude"),
            ("reason", "pin-cleared-evil"),
            ("resumed", "yes"),
            ("fresh_reason", "because"),
            ("child_pid", "12a"),
        ];
        dispatch_checked(&home, "session.relaunched", fields(&bad)).unwrap();
        let v: serde_json::Value = serde_json::from_slice(&fs::read(&output).unwrap()).unwrap();
        assert_eq!(v["fields"], serde_json::json!({"provider": "claude"}));
        // A relaunch reason is not a `reason` of the other events.
        let other = relaunch_hook(&home, "session.ended");
        dispatch_checked(&home, "session.ended", fields(&[("reason", "manual-switch")])).unwrap();
        let v: serde_json::Value = serde_json::from_slice(&fs::read(other).unwrap()).unwrap();
        assert!(v["fields"].get("reason").is_none());
        fs::remove_dir_all(home).unwrap();
    }
    #[test]
    fn a_relaunch_refused_hook_can_be_configured_and_receives_its_reason() {
        let home = setup();
        let output = relaunch_hook(&home, "session.relaunch-refused");
        assert_eq!(check(&home).unwrap(), 1);
        let sent = [("kind", "pre-spawn"), ("state", "held"), ("reason", "manual-switch"), ("from_account_id", "AM"), ("to_account_id", "FP")];
        assert_eq!(dispatch_checked(&home, "session.relaunch-refused", fields(&sent)).unwrap(), 1);
        let v: serde_json::Value = serde_json::from_slice(&fs::read(output).unwrap()).unwrap();
        for (k, want) in sent {
            assert_eq!(v["fields"][k], want, "{k}");
        }
        fs::remove_dir_all(home).unwrap();
    }
}
