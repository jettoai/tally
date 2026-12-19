//! Helpers of the window-status driver (window_status.rs): the isolated query and roster calls, the
//! fixture's capture files, the zero-write tree snapshot, uuid and ISO time handling, and the evidence rows.
use serde_json::{json, Value};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashSet};
use std::ffi::CString;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// One recorded answer: label, argv without the binary, rc, JSON.
pub type Answer = (String, Vec<String>, i32, Value);
/// What the status roster publishes for one supervisor: (home, transcriptSessionID); None when it has no row.
pub type Address = Option<(Option<String>, Option<String>)>;

pub struct Ctx {
    pub binary: String,
    pub env: Vec<(String, String)>,
    pub repo: String,
    pub thread: String,
    pub answers: RefCell<Vec<Answer>>,
}

/// Runs `argv` with exactly `env`; stdout and stderr are read while it runs, and it is killed after 10 s.
pub fn run_capture(argv: &[String], env: &[(String, String)]) -> Result<(i32, String, String), String> {
    let mut child = Command::new(&argv[0])
        .args(&argv[1..])
        .env_clear()
        .envs(env.iter().cloned())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawn {argv:?}: {e}"))?;
    let (mut out, mut err) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let read_out = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = out.read_to_end(&mut buf);
        String::from_utf8_lossy(&buf).into_owned()
    });
    let read_err = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = err.read_to_end(&mut buf);
        String::from_utf8_lossy(&buf).into_owned()
    });
    let started = Instant::now();
    let status = loop {
        match child.try_wait().map_err(|e| e.to_string())? {
            Some(s) => break s,
            None if started.elapsed() > Duration::from_secs(10) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("timed out after 10 s: {argv:?}"));
            }
            None => std::thread::sleep(Duration::from_millis(10)),
        }
    };
    let rc = status.code().ok_or_else(|| format!("ended by a signal: {argv:?}"))?;
    Ok((rc, read_out.join().unwrap_or_default(), read_err.join().unwrap_or_default()))
}

impl Ctx {
    /// `<binary> session window-status --version 1 --sid <thread> --cwd <cwd or repo> [--window-id w] extra...`
    pub fn query(&self, label: Option<&str>, extra: &[&str], window: Option<&str>, cwd: Option<&str>) -> Result<(i32, Value), String> {
        let mut argv: Vec<String> = ["session", "window-status", "--version", "1", "--sid", &self.thread, "--cwd", cwd.unwrap_or(&self.repo)]
            .iter()
            .map(|s| s.to_string())
            .collect();
        if let Some(w) = window {
            argv.extend(["--window-id".to_string(), w.to_string()]);
        }
        argv.extend(extra.iter().map(|s| s.to_string()));
        self.run_json(label, argv)
    }

    /// One CLI call that must print exactly one JSON line; recorded under `label` when given.
    pub fn run_json(&self, label: Option<&str>, args: Vec<String>) -> Result<(i32, Value), String> {
        let mut full = vec![self.binary.clone()];
        full.extend(args.iter().cloned());
        let (rc, stdout, stderr) = run_capture(&full, &self.env)?;
        let lines: Vec<&str> = stdout.lines().collect();
        if lines.len() != 1 {
            return Err(format!("{label:?}: expected one stdout line, got {stdout:?} (stderr {stderr:?})"));
        }
        let answer: Value = serde_json::from_str(lines[0]).map_err(|e| format!("{label:?}: not JSON: {e}: {stdout:?}"))?;
        if let Some(l) = label {
            self.answers.borrow_mut().push((l.to_string(), args, rc, answer.clone()));
        }
        Ok((rc, answer))
    }

    /// The (home, transcriptSessionID) the status roster publishes for one supervisor (B-6070).
    pub fn address(&self, supervisor: i32) -> Result<Address, String> {
        let argv = vec![self.binary.clone(), "--status-sessions-json".to_string()];
        let (rc, stdout, stderr) = run_capture(&argv, &self.env)?;
        if rc != 0 {
            return Err(format!("--status-sessions-json rc {rc}: {stderr}"));
        }
        let rows: Value = serde_json::from_str(&stdout).map_err(|e| format!("roster is not JSON: {e}"))?;
        let rows = rows.as_array().ok_or("roster is not a list")?;
        Ok(rows.iter().find(|r| r["supervisorPid"] == supervisor).map(|r| {
            (r["home"].as_str().map(String::from), r["transcriptSessionID"].as_str().map(String::from))
        }))
    }
}

pub fn read_json(path: &Path) -> Option<Value> {
    serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()
}

pub fn verdict(answer: &Value) -> String {
    format!("{}/{}", answer["state"].as_str().unwrap_or("?"), answer["reason"].as_str().unwrap_or("?"))
}

/// The ws-capture-* records in `home` not yet seen, by name.
pub fn captures(home: &Path, seen: &HashSet<String>) -> Vec<(String, Value)> {
    let mut names: Vec<String> = std::fs::read_dir(home)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.starts_with("ws-capture-") && !seen.contains(n))
        .collect();
    names.sort();
    names.into_iter().filter_map(|n| read_json(&home.join(&n)).map(|r| (n, r))).collect()
}

/// (path, size, mtime ns, inode) of everything under `root`, links not followed: the zero-write comparison.
pub fn tree(root: &Path) -> Vec<(String, u64, i128, u64)> {
    fn walk(dir: &Path, rows: &mut Vec<(String, u64, i128, u64)>) {
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let path = entry.path();
            let Ok(info) = std::fs::symlink_metadata(&path) else { continue };
            rows.push((path.display().to_string(), info.size(), info.mtime() as i128 * 1_000_000_000 + info.mtime_nsec() as i128, info.ino()));
            if info.is_dir() {
                walk(&path, rows);
            }
        }
    }
    let mut rows = Vec::new();
    walk(root, &mut rows);
    rows.sort();
    rows
}

/// A fresh directory under the temp dir, as its canonical path (the supervisor reports real paths).
pub fn mkdtemp(prefix: &str) -> Result<std::path::PathBuf, String> {
    let template = CString::new(format!("{}/{prefix}XXXXXX", std::env::temp_dir().display())).map_err(|e| e.to_string())?;
    let mut raw = template.into_bytes_with_nul();
    // SAFETY: a writable, NUL-terminated template buffer that mkdtemp rewrites in place.
    let made = unsafe { libc::mkdtemp(raw.as_mut_ptr().cast()) };
    if made.is_null() {
        return Err("mkdtemp failed".into());
    }
    raw.pop();
    std::fs::canonicalize(String::from_utf8_lossy(&raw).as_ref()).map_err(|e| e.to_string())
}

pub fn uuid4() -> String {
    let mut b = [0u8; 16];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).expect("/dev/urandom");
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

pub fn is_uuid(s: &str) -> bool {
    let parts: Vec<&str> = s.split('-').collect();
    parts.len() == 5
        && [8, 4, 4, 4, 12].iter().zip(&parts).all(|(n, p)| p.len() == *n && p.chars().all(|c| c.is_ascii_hexdigit()))
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * ((m + 9) % 12) + 2) / 5 + d - 1;
    era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
}

fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

/// Now as `YYYY-MM-DDTHH:MM:SSZ` (UTC, whole seconds).
pub fn iso_now() -> String {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    let (y, m, d) = civil_from_days(secs.div_euclid(86400));
    let t = secs.rem_euclid(86400);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", t / 3600, t % 3600 / 60, t % 60)
}

/// `YYYY-MM-DDTHH:MM:SS[.fraction]Z` (or `+00:00`) as microseconds since the epoch; the fraction is kept.
pub fn parse_iso_us(s: &str) -> Option<i64> {
    let body = s.strip_suffix('Z').or_else(|| s.strip_suffix("+00:00"))?;
    let (date, time) = body.split_once('T')?;
    let d: Vec<i64> = date.split('-').map(|x| x.parse().ok()).collect::<Option<_>>()?;
    let (clock, fraction) = time.split_once('.').unwrap_or((time, ""));
    let t: Vec<i64> = clock.split(':').map(|x| x.parse().ok()).collect::<Option<_>>()?;
    if d.len() != 3 || t.len() != 3 || !fraction.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let micros: i64 = format!("{fraction:0<6}")[..6].parse().ok()?;
    Some(((days_from_civil(d[0], d[1], d[2]) * 86400 + t[0] * 3600 + t[1] * 60 + t[2]) * 1_000_000) + micros)
}

/// Python's `str(value)` for the scalar kinds the answers hold, for token keys.
fn text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Null => "None".into(),
        other => other.to_string(),
    }
}

/// De-identifies answers: pids, start times, thread, window ids and homes become numbered tokens, and the
/// fixture root becomes `/fixture/repo`.
pub struct Cleaner<'a> {
    pub root: &'a str,
    pub thread: &'a str,
    tokens: BTreeMap<(String, String), String>,
}

impl<'a> Cleaner<'a> {
    pub fn new(root: &'a str, thread: &'a str) -> Self {
        Cleaner { root, thread, tokens: BTreeMap::new() }
    }

    fn token(&mut self, kind: &str, value: &Value) -> Value {
        let key = (kind.to_string(), text(value));
        let n = 1 + self.tokens.keys().filter(|k| k.0 == kind).count();
        json!(self.tokens.entry(key).or_insert_with(|| format!("<{kind}-{n}>")).clone())
    }

    pub fn clean(&mut self, value: &Value, key: Option<&str>) -> Value {
        match value {
            Value::Object(map) => Value::Object(map.iter().map(|(k, v)| (k.clone(), self.clean(v, Some(k)))).collect()),
            Value::Array(items) => Value::Array(items.iter().map(|v| self.clean(v, None)).collect()),
            _ => match key {
                Some("supervisorPid" | "childPid") => self.token("pid", value),
                Some("supervisorStartedAt" | "childStartedAt") => self.token("start", value),
                Some("sid") => self.token("thread", value),
                Some("windowId") => self.token("window", value),
                Some("home") => self.token("home", value),
                _ => match value.as_str() {
                    Some(s) if s.starts_with(self.root) => json!("/fixture/repo"),
                    Some(s) if is_uuid(s) => {
                        let kind = if s == self.thread { "thread" } else { "window" };
                        self.token(kind, value)
                    }
                    _ => value.clone(),
                },
            },
        }
    }
}
