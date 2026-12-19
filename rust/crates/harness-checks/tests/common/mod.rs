//! Port of tests/harness/fixture.py: an isolated source/target/project/state/skills tree plus a runner for the
//! swiftc-built harness binary. Each check file uses a subset, hence the allow.
#![allow(dead_code)]
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

static COUNTER: AtomicUsize = AtomicUsize::new(0);
const TIMEOUT: Duration = Duration::from_secs(15);

/// A missing binary is a failure, never a skip: a skipped suite would report green.
pub fn binary() -> String {
    std::env::var("TALLY_HARNESS_TEST_BINARY")
        .unwrap_or_else(|_| panic!("TALLY_HARNESS_TEST_BINARY is not set (run tests/run-harness-tests.sh)"))
}

pub fn p(path: &Path) -> &str {
    path.to_str().expect("utf-8 path")
}

pub fn to_json(value: &Value) -> String {
    serde_json::to_string(value).expect("serialize")
}

/// run_cli result: parsed JSON when stdout is non-empty, otherwise stderr text.
pub enum Out {
    Json(Value),
    Text(String),
}

impl Out {
    pub fn json(&self) -> &Value {
        match self {
            Out::Json(value) => value,
            Out::Text(text) => panic!("expected JSON output, got text: {text}"),
        }
    }

    /// Python `assertIn` over the result: substring for text, element for a list, key for an object.
    pub fn contains(&self, needle: &str) -> bool {
        match self {
            Out::Text(text) => text.contains(needle),
            Out::Json(Value::Array(items)) => items.iter().any(|item| item == needle),
            Out::Json(Value::Object(map)) => map.contains_key(needle),
            Out::Json(Value::String(text)) => text.contains(needle),
            Out::Json(_) => false,
        }
    }
}

impl std::ops::Index<&str> for Out {
    type Output = Value;
    fn index(&self, key: &str) -> &Value {
        &self.json()[key]
    }
}

pub struct Fixture {
    pub root: PathBuf,
    pub source: PathBuf,
    pub target: PathBuf,
    pub project: PathBuf,
    pub state: PathBuf,
    pub skills: PathBuf,
    pub config: PathBuf,
    pub options: Vec<String>,
    pub manifest_path: PathBuf,
    pub manifest: Value,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

impl Fixture {
    pub fn new() -> Fixture {
        binary();
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let root = std::env::temp_dir().join(format!("tally-harness-{}-{n}", std::process::id()));
        std::fs::create_dir_all(&root).expect("create root");
        // The product stores canonical paths (macOS /var -> /private/var); compare against the same form.
        let root = root.canonicalize().expect("canonicalize root");
        let (source, target, project) = (root.join("claude"), root.join("codex"), root.join("project"));
        for dir in [&source, &target, &project] {
            std::fs::create_dir(dir).expect("mkdir");
        }
        let (state, skills, config) = (root.join("state"), root.join("skills"), source.join("settings.json"));
        let options = ["--scope", "user", "--source-home", p(&source), "--target-home", p(&target),
                       "--skills-root", p(&skills), "--state-root", p(&state)]
            .map(String::from).to_vec();
        let fixture = Fixture { root, source, target, project, state, skills, config, options,
                                manifest_path: PathBuf::new(), manifest: Value::Null };
        fixture.write_json(&fixture.config, &json!({"hooks": {}}));
        fixture
    }

    pub fn write(&self, path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().expect("parent")).expect("mkdir -p");
        std::fs::write(path, text).expect("write");
    }

    pub fn write_json(&self, path: &Path, value: &Value) {
        self.write(path, &to_json(value));
    }

    /// Process environment as the runner passes it: inherited, plus the two homes, minus the binary variable.
    pub fn env_vars(&self) -> Vec<(String, String)> {
        let mut vars: Vec<(String, String)> = std::env::vars()
            .filter(|(key, _)| !["TALLY_HARNESS_TEST_BINARY", "CODEX_HOME", "CLAUDE_CONFIG_DIR"].contains(&key.as_str()))
            .collect();
        vars.push(("CODEX_HOME".into(), p(&self.target).into()));
        vars.push(("CLAUDE_CONFIG_DIR".into(), p(&self.source).into()));
        vars
    }

    pub fn run_cli(&self, args: &[&str], code: i32) -> Out {
        self.run_full(args, None, code, None)
    }

    pub fn run_json(&self, args: &[&str], input: &Value, code: i32) -> Out {
        self.run_full(args, Some(&to_json(input)), code, None)
    }

    pub fn run_full(&self, args: &[&str], input: Option<&str>, code: i32, env: Option<Vec<(String, String)>>) -> Out {
        let mut child = Command::new(binary())
            .args(args).current_dir(&self.project)
            .env_clear().envs(env.unwrap_or_else(|| self.env_vars()))
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
            .spawn().expect("spawn harness binary");
        let mut stdin = child.stdin.take().expect("stdin");
        let text = input.unwrap_or("").to_string();
        let writer = std::thread::spawn(move || { let _ = stdin.write_all(text.as_bytes()); });
        let (mut stdout, mut stderr) = (child.stdout.take().expect("stdout"), child.stderr.take().expect("stderr"));
        let out = std::thread::spawn(move || { let mut b = Vec::new(); let _ = stdout.read_to_end(&mut b); b });
        let err = std::thread::spawn(move || { let mut b = Vec::new(); let _ = stderr.read_to_end(&mut b); b });
        let started = Instant::now();
        let status = loop {
            if let Some(status) = child.try_wait().expect("try_wait") {
                break status;
            }
            if started.elapsed() > TIMEOUT {
                let _ = child.kill();
                let _ = child.wait();
                panic!("timed out after {TIMEOUT:?}: {args:?}");
            }
            std::thread::sleep(Duration::from_millis(10));
        };
        let _ = writer.join();
        let stdout = String::from_utf8_lossy(&out.join().expect("stdout thread")).into_owned();
        let stderr = String::from_utf8_lossy(&err.join().expect("stderr thread")).into_owned();
        assert_eq!(status.code(), Some(code), "args={args:?}\nstdout={stdout}\nstderr={stderr}");
        if stdout.is_empty() {
            Out::Text(stderr)
        } else {
            Out::Json(serde_json::from_str(&stdout).unwrap_or_else(|e| panic!("stdout is not JSON ({e}): {stdout}")))
        }
    }

    pub fn harness(&self, action: &str, selection: &[&str], code: i32) -> Out {
        let mut args = vec!["harness", action];
        args.extend(self.options.iter().map(String::as_str));
        args.extend(selection);
        self.run_cli(&args, code)
    }

    pub fn hook_source(&self) {
        self.hook_source_with(&json!({}), None, "", "PreToolUse", &[]);
    }

    /// Registers one hook in the source settings. Without `command`, a gate.sh printing `output` is written.
    pub fn hook_source_with(&self, output: &Value, command: Option<&str>, matcher: &str, event: &str, handler: &[(&str, Value)]) {
        let command = match command {
            Some(command) => command.to_string(),
            None => {
                let script = self.source.join("hooks/gate.sh");
                self.write(&script, &format!("cat >/dev/null\ncat <<'TALLY_JSON'\n{}\nTALLY_JSON\n", to_json(output)));
                format!("/bin/bash {}", p(&script))
            }
        };
        let mut row = json!({"type": "command", "command": command});
        for (key, value) in handler {
            row[*key] = value.clone();
        }
        self.write_json(&self.config, &json!({"hooks": {event: [{"matcher": matcher, "hooks": [row]}]}}));
    }

    /// Bridge/security fixtures explicitly select every available item; default-policy checks call
    /// `harness("install", &[], 0)` directly.
    pub fn install(&mut self) -> Out {
        let plan = self.harness("plan", &[], 0);
        let mut selection: Vec<String> = Vec::new();
        for row in plan["hooks"].as_array().expect("plan.hooks") {
            if row["disposition"] == "protocol-candidate" {
                selection.extend(["--hook".into(), row["id"].as_str().expect("hook id").into()]);
            }
        }
        for row in plan["skillCandidates"].as_array().expect("plan.skillCandidates") {
            let name = Path::new(row["source"].as_str().expect("skill source")).file_name().expect("name");
            selection.extend(["--skill".into(), name.to_str().expect("utf-8").into()]);
        }
        let result = self.harness("install", &selection.iter().map(String::as_str).collect::<Vec<_>>(), 0);
        self.manifest_path = PathBuf::from(result["manifest"].as_str().expect("manifest path"));
        self.manifest = serde_json::from_slice(&std::fs::read(&self.manifest_path).expect("read manifest")).expect("manifest JSON");
        result
    }

    pub fn event(&self, tool: &str, input: Option<Value>) -> Value {
        json!({"hook_event_name": "PreToolUse", "session_id": "session-A", "cwd": p(&self.project),
               "tool_name": tool, "tool_input": input.unwrap_or_else(|| json!({"command": "true"}))})
    }

    pub fn bridge(&self, event: Option<Value>, code: i32, index: usize, env: Option<Vec<(String, String)>>) -> Out {
        let id = self.manifest["hooks"][index]["id"].as_str().expect("hook id");
        let event = event.unwrap_or_else(|| self.event("Bash", None));
        self.run_full(&["codex-hook", "--manifest", p(&self.manifest_path), "--entry", id], Some(&to_json(&event)), code, env)
    }

    pub fn inbox(&self, verb: &str, extra: &[&str], code: i32) -> Out {
        let (inbox, root) = (p(&self.target), p(&self.root.join("inbox")).to_string());
        let mut args = vec!["inbox", verb, "--provider", "codex", "--home", inbox, "--project", p(&self.project), "--root", &root];
        args.extend(extra);
        self.run_cli(&args, code)
    }
}

/// Python `Path.rglob("*")`: every path under `dir`, links not followed.
pub fn tree(dir: &Path) -> BTreeSet<PathBuf> {
    let mut found = BTreeSet::new();
    let mut pending = vec![dir.to_path_buf()];
    while let Some(next) = pending.pop() {
        for entry in std::fs::read_dir(&next).expect("read_dir") {
            let path = entry.expect("entry").path();
            if std::fs::symlink_metadata(&path).expect("metadata").is_dir() {
                pending.push(path.clone());
            }
            found.insert(path);
        }
    }
    found
}
