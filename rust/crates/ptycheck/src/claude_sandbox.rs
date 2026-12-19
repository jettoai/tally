//! A real Claude Code started on a pseudo terminal inside a throwaway root, with nothing typed into it.
//!
//! One `Sandbox` is its own HOME, CFFIXED_USER_HOME, TMPDIR, CLAUDE_CONFIG_DIR and project folder (no
//! ancestor holds project hooks). It never copies a credential: the config home is blank, and the only
//! sign-in stand-in is a made-up API key that is never sent anywhere useful (no prompt is ever sent, so
//! no model request is made). Used by `claude-settings-matrix` (design 10.2) and `claude-identity-probe`
//! (design 10.1). Hook sentinels are `tally-ptycheck sentinel`, a Rust process that only appends a line.

use crate::handoffexit::{env_for, wait_until};
use crate::Child;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// A made-up key and the last 20 characters Claude Code records once it has been "approved".
pub const FAKE_KEY: &str = "sk-ant-api03-ptycheck-not-a-real-key-0000000000000000000000000000";

pub struct Sandbox {
    pub root: PathBuf,
    pub home: PathBuf,
    pub config: PathBuf,
    pub cwd: PathBuf,
    pub tmp: PathBuf,
    pub log: PathBuf,
    pub claude: String,
}

pub struct Opts {
    pub args: Vec<String>,
    /// Pre-accept the folder trust dialog in the sandbox's own `.claude.json`.
    pub trusted: bool,
    /// Present a made-up API key (and its "approved" record) so the first-run login screens are skipped.
    pub fake_key: bool,
    pub extra_env: Vec<(String, String)>,
}

impl Default for Opts {
    fn default() -> Self {
        Opts { args: vec![], trusted: true, fake_key: true, extra_env: vec![] }
    }
}

pub use tally_terminal_host::launch::shell_quote;

impl Sandbox {
    pub fn new(label: &str, claude: &str) -> Result<Sandbox, String> {
        let base = std::env::var("PTYCHECK_SANDBOX_BASE").map_err(|_| "set PTYCHECK_SANDBOX_BASE to an empty scratch folder".to_string())?;
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
        let root = Path::new(&base).join(format!("{label}-{stamp}-{}", std::process::id()));
        let s = Sandbox {
            home: root.join("home"),
            config: root.join("config"),
            cwd: root.join("project"),
            tmp: root.join("tmp"),
            log: root.join("sentinel.log"),
            root,
            claude: claude.to_string(),
        };
        for d in [&s.home, &s.config, &s.cwd, &s.tmp] {
            std::fs::create_dir_all(d).map_err(|e| format!("{}: {e}", d.display()))?;
        }
        // The real path, so a transcript path Claude reports compares equal (macOS /tmp and /private/tmp).
        let real = std::fs::canonicalize(&s.cwd).map_err(|e| e.to_string())?;
        Ok(Sandbox { cwd: real, ..s })
    }

    /// The handler a settings file carries: this binary appending one line under `tag`.
    pub fn hook(&self, tag: &str) -> Value {
        let exe = std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_default();
        json!({"type": "command", "command": format!("exec {} sentinel {} {}", shell_quote(&exe), shell_quote(&self.log.display().to_string()), tag), "timeout": 10})
    }

    pub fn write_json(&self, path: &Path, v: &Value) {
        if let Some(d) = path.parent() {
            let _ = std::fs::create_dir_all(d);
        }
        std::fs::write(path, serde_json::to_vec_pretty(v).unwrap()).expect("write settings");
    }

    fn prepare_state(&self, o: &Opts) {
        let mut state = json!({"hasCompletedOnboarding": true, "theme": "dark", "numStartups": 5, "firstStartTime": "2026-01-01T00:00:00.000Z"});
        if o.trusted {
            state["projects"] = json!({ self.cwd.display().to_string(): {"hasTrustDialogAccepted": true, "hasCompletedProjectOnboarding": true, "allowedTools": []} });
        }
        if o.fake_key {
            state["customApiKeyResponses"] = json!({"approved": [&FAKE_KEY[FAKE_KEY.len() - 20..]], "rejected": []});
        }
        self.write_json(&self.config.join(".claude.json"), &state);
    }

    /// Starts Claude with `o.args` (no prompt, no input) and returns the pty child.
    pub fn start(&self, o: &Opts) -> Child {
        self.prepare_state(o);
        let mut extra: Vec<(&str, String)> = vec![
            ("CLAUDE_CONFIG_DIR", self.config.display().to_string()),
            ("DISABLE_AUTOUPDATER", "1".into()),
            ("DISABLE_TELEMETRY", "1".into()),
            ("DISABLE_ERROR_REPORTING", "1".into()),
            ("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1".into()),
        ];
        if o.fake_key {
            extra.push(("ANTHROPIC_API_KEY", FAKE_KEY.into()));
        }
        for (k, v) in &o.extra_env {
            extra.push((k.as_str(), v.clone()));
        }
        let bin = Path::new("/usr/bin");
        let env = env_for(&self.home, bin, &self.tmp, &extra);
        let assignments: Vec<String> = env.iter().map(|(k, v)| format!("{k}={}", shell_quote(v))).collect();
        let mut argv = vec![shell_quote(&self.claude), "--strict-mcp-config".into(), "--mcp-config".into(), shell_quote(r#"{"mcpServers":{}}"#)];
        argv.extend(o.args.iter().map(|a| shell_quote(a)));
        let line = format!("cd {} && exec env -i {} {}", shell_quote(&self.cwd.display().to_string()), assignments.join(" "), argv.join(" "));
        Child::spawn(&["/bin/sh", "-c", &line])
    }

    /// `tag -> lines` of the sentinel log: each line is `tag event source stdin_bytes`.
    pub fn sentinel_lines(&self, tag: &str) -> Vec<String> {
        std::fs::read_to_string(&self.log).unwrap_or_default().lines().filter(|l| l.split(' ').next() == Some(tag)).map(String::from).collect()
    }

    /// Waits until `done` holds or `secs` pass, then `settle` more seconds (so a second, late run is seen).
    pub fn watch(&self, kid: &mut [Child], secs: u64, settle: u64, mut done: impl FnMut() -> bool) -> bool {
        let ok = wait_until(kid, secs, &mut done);
        wait_until(kid, settle, || false);
        ok
    }

    /// Ends the child (and its group) and drops the root's processes; never touches anything outside the root.
    pub fn end(&self, kid: Child) {
        // SAFETY: the pty child is its own session and group leader; this ends only that group.
        unsafe { libc::kill(-kid.pid, libc::SIGKILL) };
        drop(kid);
    }
}

/// The text of a pty capture with terminal escape sequences removed.
pub fn plain(output: &[u8]) -> String {
    let text = String::from_utf8_lossy(output);
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            match chars.next() {
                Some('[') => {
                    for n in chars.by_ref() {
                        if ('@'..='~').contains(&n) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    while let Some(n) = chars.next() {
                        if n == '\u{7}' || (n == '\u{1b}' && chars.next() == Some('\\')) {
                            break;
                        }
                    }
                }
                _ => {}
            }
        } else if c == '\r' || c == '\n' || !c.is_control() {
            out.push(if c == '\r' { '\n' } else { c });
        }
    }
    out
}

/// `tally-ptycheck sentinel <log> <tag> [text]`: appends `tag event source bytes` for the hook input on
/// stdin, prints `text` (a status line's output) if given, writes nothing else, exits 0.
pub fn sentinel(args: &[String]) -> i32 {
    use std::io::{Read, Write};
    let mut input = Vec::new();
    let _ = std::io::stdin().take(65_536).read_to_end(&mut input);
    let v: Value = serde_json::from_slice(&input).unwrap_or(Value::Null);
    let field = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("-").to_string();
    let line = format!("{} {} {} {}\n", args[1], field("hook_event_name"), field("source"), input.len());
    let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&args[0]).expect("sentinel log");
    let _ = f.write_all(line.as_bytes());
    if let Some(text) = args.get(2) {
        print!("{text}");
    }
    0
}
