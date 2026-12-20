//! Coordinate simultaneous interactive launches for the same pending Tally hooks.
//! No trust decisions, terminal input, or writes to Codex configuration. Unknown
//! responses, third party prompts and timeouts leave startup entirely to Codex.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

type Registration = (String, String);

fn receipt(path: &Path) -> Option<Value> {
    let file = File::open(path).ok()?;
    if !file.metadata().ok()?.is_file() {
        return None;
    }
    serde_json::from_reader(file.take(1024 * 1024)).ok()
}

fn matches_path(field: &Value, path: &Path) -> bool {
    field
        .as_str()
        .and_then(|p| Path::new(p).canonicalize().ok())
        .as_deref()
        == Some(path)
}

fn registrations(root: &Path, source: &Path) -> Vec<Registration> {
    let mut owned = vec![];
    if let Some(m) = receipt(&root.join("harness/tools/manifest.json")) {
        if m["phase"] == "installed" && m["schema"] == 1 {
            for r in m["registrations"].as_array().into_iter().flatten() {
                if r["provider"] == "codex" && matches_path(&r["path"], source) {
                    if let (Some(event), Some(command)) =
                        (r["event"].as_str(), r["command"].as_str())
                    {
                        owned.push((event.to_ascii_lowercase(), command.to_owned()));
                    }
                }
            }
        }
    }
    if let Some(m) = receipt(&root.join("codex-session-hooks.json")) {
        if m["paths"]
            .as_array()
            .is_some_and(|a| a.iter().any(|v| matches_path(v, source)))
        {
            if let Some(cmd) = m["command"].as_str() {
                for event in ["sessionstart", "userpromptsubmit", "permissionrequest"] {
                    owned.push((event.into(), cmd.into()));
                }
            }
        }
    }
    owned
}

fn fingerprint(
    response: &Value,
    home: &Path,
    cwd: &Path,
    source: &Path,
    owned: &[Registration],
) -> Option<String> {
    let rows = response["result"]["data"].as_array()?;
    // Foundation can spell a canonical path under /private/tmp as /tmp.
    if rows.len() != 1 || !matches_path(&rows[0]["cwd"], &cwd.canonicalize().ok()?) {
        return None;
    }
    let mut pending = vec![];
    for h in rows[0]["hooks"].as_array()? {
        if !h["enabled"].as_bool()? || h["trustStatus"] == "trusted" {
            continue;
        }
        if !matches!(h["trustStatus"].as_str()?, "untrusted" | "modified")
            || !matches_path(&h["sourcePath"], source)
            || h["handlerType"] != "command"
        {
            return None;
        }
        let event = h["eventName"].as_str()?.to_ascii_lowercase();
        let command = h["command"].as_str()?;
        if !owned.iter().any(|(e, c)| e == &event && c == command) {
            return None;
        }
        let (key, hash) = (h["key"].as_str()?, h["currentHash"].as_str()?);
        if key.is_empty() || hash.is_empty() {
            return None;
        }
        pending.push((key, hash, event, command));
    }
    if pending.is_empty() {
        return None;
    }
    pending.sort_unstable();
    let bytes = serde_json::to_vec(&(home, source, pending)).ok()?;
    Some(format!("{:x}", Sha256::digest(bytes)))
}

fn rpc(mut input: impl Write, output: impl Read, cwd: &Path) -> Option<Value> {
    let mut lines = BufReader::new(output.take(2 * 1024 * 1024)).lines();
    let mut reply = |id: u64| -> Option<Value> {
        for line in lines.by_ref() {
            let v: Value = serde_json::from_str(&line.ok()?).ok()?;
            if v["id"] == id {
                return (v.get("error").is_none() && v.get("result").is_some()).then_some(v);
            }
        }
        None
    };
    writeln!(input, "{}",json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{
        "clientInfo":{"name":"tally_harness","version":"1"},"capabilities":{"experimentalApi":true}}})).ok()?;
    input.flush().ok()?;
    reply(1)?;
    writeln!(
        input,
        "{}",
        json!({"jsonrpc":"2.0","method":"initialized","params":{}})
    )
    .ok()?;
    writeln!(
        input,
        "{}",
        json!({"jsonrpc":"2.0","id":2,"method":"hooks/list","params":{"cwds":[cwd]}})
    )
    .ok()?;
    input.flush().ok()?;
    reply(2)
}

fn probe(binary: &Path, home: &Path, cwd: &Path, timeout: Duration) -> Option<Value> {
    let mut child = Command::new(binary)
        .args(["app-server", "--listen", "stdio://"])
        .current_dir(cwd)
        .env("CODEX_HOME", home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let (send, recv) = mpsc::channel();
    let input = child.stdin.take();
    let output = child.stdout.take();
    let dir = cwd.to_owned();
    let result = thread::Builder::new()
        .spawn(move || {
            if let (Some(i), Some(o)) = (input, output) {
                let _ = send.send(rpc(i, o, &dir));
            }
        })
        .ok()
        .and_then(|_| recv.recv_timeout(timeout).ok())
        .flatten();
    // Only the private stdio probe belongs to us. Never signal a terminal or agent.
    let _ = child.kill();
    let _ = child.wait();
    result
}

fn acquire(
    root: &Path,
    timeout: Duration,
    mut inspect: impl FnMut() -> Option<String>,
) -> Option<File> {
    let key = inspect()?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(root.join(format!("codex-review-{key}.lock")))
        .ok()?;
    let start = Instant::now();
    let mut waited = false;
    loop {
        match lock.try_lock() {
            Ok(()) => {
                if waited && inspect()? != key {
                    return None;
                }
                eprintln!("[Tally] Review the pending Tally hooks in Codex. Tally never selects Trust all.");
                return Some(lock);
            }
            Err(TryLockError::WouldBlock) if start.elapsed() < timeout => {
                if !waited {
                    eprintln!("[Tally] Waiting for another Codex window to review the same hooks (up to 90s).");
                    waited = true;
                }
                thread::sleep(Duration::from_millis(200));
            }
            _ => return None,
        }
    }
}

pub fn coordinate(binary: &Path, home: &Path, cwd: &Path, root: &Path) -> Option<File> {
    if !binary.is_absolute() || !home.is_absolute() || !cwd.is_absolute() {
        return None;
    }
    let home = home.canonicalize().ok()?;
    let source = home.join("hooks.json").canonicalize().ok()?;
    let owned = registrations(root, &source);
    if owned.is_empty() {
        return None;
    }
    acquire(root, Duration::from_secs(90), || {
        let response = probe(binary, &home, cwd, Duration::from_secs(3))?;
        fingerprint(&response, &home, cwd, &source, &owned)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Temp(PathBuf);
    impl Temp {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let path = std::env::temp_dir().join(format!(
                "tally-review-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            Self(path.canonicalize().unwrap())
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn only_exact_pending_receipted_hooks_share_a_review() {
        let dir = Temp::new();
        let root = &dir.0;
        let source = root.join("hooks.json");
        fs::write(&source, "{}").unwrap();
        let hook = json!({"enabled":true,"sourcePath":source,"command":"ty status-hook","eventName":"sessionStart","handlerType":"command","key":"k","currentHash":"h","trustStatus":"untrusted"});
        let response = |hooks: Value| json!({"result":{"data":[{"cwd":root,"hooks":hooks}]}});
        let id = |home: &Path, hooks: Value| {
            fingerprint(
                &response(hooks),
                home,
                root,
                &source,
                &registrations(root, &source),
            )
        };
        assert_eq!(id(root, json!([hook])), None);
        fs::write(
            root.join("codex-session-hooks.json"),
            json!({"paths":[source],"command":"ty status-hook"}).to_string(),
        )
        .unwrap();
        let key = id(root, json!([hook])).unwrap();
        let alias = root.join("Work/..");
        fs::create_dir(root.join("Work")).unwrap();
        assert_eq!(
            fingerprint(
                &response(json!([hook])),
                root,
                &alias,
                &source,
                &registrations(root, &source)
            ),
            Some(key.clone())
        );
        assert_ne!(id(&root.join("other"), json!([hook])).unwrap(), key);
        for (field, value) in [
            ("trustStatus", json!("trusted")),
            ("enabled", json!(false)),
            ("command", json!("other")),
            ("eventName", json!("stop")),
            ("key", json!("")),
            ("sourcePath", json!(root)),
            ("currentHash", Value::Null),
        ] {
            let mut different = hook.clone();
            different[field] = value;
            assert_eq!(id(root, json!([different])), None, "{field}");
        }
        let mut other = hook.clone();
        other["currentHash"] = json!("changed");
        other["trustStatus"] = json!("modified");
        assert_ne!(id(root, json!([other])).unwrap(), key);
        other["command"] = json!("not owned");
        assert_eq!(id(root, json!([hook, other])), None);
        let path = root.join("harness/tools");
        fs::create_dir_all(&path).unwrap();
        fs::write(path.join("manifest.json"),json!({"phase":"installed","schema":1,"registrations":[{"provider":"codex","event":"SessionStart","command":"ty tools","path":source}]}).to_string()).unwrap();
        other["command"] = json!("ty tools");
        assert_eq!(
            id(root, json!([hook, other])).unwrap(),
            id(root, json!([other, hook])).unwrap()
        );
    }

    #[test]
    fn followers_reinspect_after_leader_exits_and_never_grant_trust() {
        let dir = Temp::new();
        let leader = acquire(&dir.0, Duration::ZERO, || Some("same".into())).unwrap();
        assert!(acquire(&dir.0, Duration::ZERO, || Some("same".into())).is_none());
        assert!(acquire(&dir.0, Duration::ZERO, || Some("other".into())).is_some());
        let mut checks = 0;
        thread::scope(|scope| {
            scope.spawn(move || {
                thread::sleep(Duration::from_millis(80));
                drop(leader);
            });
            let result = acquire(&dir.0, Duration::from_secs(4), || {
                checks += 1;
                (checks == 1).then(|| "same".into())
            });
            assert!(result.is_none());
        });
        assert_eq!(checks, 2);
        assert!(acquire(&dir.0, Duration::ZERO, || Some("same".into())).is_some());
    }

    #[test]
    fn only_native_list_is_requested_and_rpc_errors_fall_back() {
        let mut input = vec![];
        let output =
            b"{\"id\":1,\"result\":{}}\n{\"method\":\"notify\"}\n{\"id\":2,\"result\":{}}\n";
        assert!(rpc(&mut input, &output[..], Path::new("/a path")).is_some());
        let sent: Vec<Value> = input
            .lines()
            .map(|s| serde_json::from_str(&s.unwrap()).unwrap())
            .collect();
        assert_eq!(
            sent.iter()
                .map(|v| v["method"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["initialize", "initialized", "hooks/list"]
        );
        assert_eq!(sent[2]["params"]["cwds"], json!(["/a path"]));
        assert!(rpc(vec![], &b"{\"id\":1,\"error\":{}}\n"[..], Path::new("/")).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn stuck_probe_is_bounded() {
        use std::os::unix::fs::PermissionsExt;
        let dir = Temp::new();
        let binary = dir.0.join("fake-codex");
        fs::write(&binary, "#!/bin/sh\nexec /bin/sleep 15\n").unwrap();
        fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
        let start = Instant::now();
        assert!(probe(&binary, &dir.0, &dir.0, Duration::from_millis(100)).is_none());
        assert!(start.elapsed() < Duration::from_secs(5));
    }
}
