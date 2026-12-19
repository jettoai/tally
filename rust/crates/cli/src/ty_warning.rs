//! Read and update the shared Claude quota warning settings.
use serde_json::{json, Map, Value};
use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};

pub const HELP: &str = "usage: ty warning [--threshold 0..15] [--messages status|advice|off] [--json]\n\nShow or update Claude quota warnings. 0 warns only when quota is exhausted.";
static NEXT: AtomicU64 = AtomicU64::new(0);

#[derive(Default)]
struct Options {
    threshold: Option<u64>,
    messages: Option<String>,
    json: bool,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut opts = Options::default();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" if !opts.json => opts.json = true,
            "--threshold" if opts.threshold.is_none() => {
                i += 1;
                let raw = args.get(i).ok_or("--threshold requires a value")?;
                if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
                    return Err("invalid threshold".into());
                }
                let value = raw.parse::<u64>().map_err(|_| "invalid threshold")?;
                if value > 15 {
                    return Err("threshold must be between 0 and 15".into());
                }
                opts.threshold = Some(value);
            }
            "--messages" if opts.messages.is_none() => {
                i += 1;
                let value = args.get(i).ok_or("--messages requires a value")?;
                if !matches!(value.as_str(), "status" | "advice" | "off") {
                    return Err("invalid messages mode".into());
                }
                opts.messages = Some(value.clone());
            }
            _ => return Err(format!("invalid argument: {}", args[i])),
        }
        i += 1;
    }
    Ok(opts)
}

fn load(path: &Path) -> Result<Map<String, Value>, String> {
    let data = match fs::read(path) {
        Ok(data) => data,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(e) => return Err(format!("cannot read settings: {e}")),
    };
    let doc: Value = serde_json::from_slice(&data).map_err(|e| format!("invalid settings: {e}"))?;
    let map = doc
        .as_object()
        .ok_or("invalid settings: expected object")?
        .clone();
    if let Some(v) = map.get("threshold") {
        if !v.is_null() && !v.as_u64().is_some_and(|n| n <= 15) {
            return Err("invalid settings: threshold".into());
        }
    }
    for key in ["statusOnly", "messagesEnabled"] {
        if let Some(v) = map.get(key) {
            if !v.is_null() && !v.is_boolean() {
                return Err(format!("invalid settings: {key}"));
            }
        }
    }
    Ok(map)
}

fn atomic_write(path: &Path, data: &[u8]) -> io::Result<()> {
    let dir = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing parent"))?;
    fs::create_dir_all(dir)?;
    let mut temporary = None;
    for _ in 0..32 {
        let name = format!(
            ".quota-warning.{}.{}.tmp",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let candidate = dir.join(name);
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&candidate)
        {
            Ok(file) => {
                temporary = Some((candidate, file));
                break;
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    let (tmp, mut file) = temporary.ok_or_else(|| {
        io::Error::new(io::ErrorKind::AlreadyExists, "cannot create temporary file")
    })?;
    let result = (|| {
        file.write_all(data)?;
        file.sync_all()?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

fn execute(path: &Path, opts: &Options) -> Result<Value, String> {
    let mut map = load(path)?;
    if let Some(n) = opts.threshold {
        map.insert("threshold".into(), json!(n));
    }
    if let Some(mode) = opts.messages.as_deref() {
        map.insert("messagesEnabled".into(), json!(mode != "off"));
        if mode != "off" {
            map.insert("statusOnly".into(), json!(mode == "status"));
        }
    }
    if opts.threshold.is_some() || opts.messages.is_some() {
        let data = serde_json::to_vec_pretty(&map).map_err(|e| e.to_string())?;
        atomic_write(path, &data).map_err(|e| format!("cannot save settings: {e}"))?;
    }
    let threshold = map.get("threshold").and_then(Value::as_u64).unwrap_or(15);
    let enabled = map
        .get("messagesEnabled")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let status = map
        .get("statusOnly")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    Ok(
        json!({"threshold": threshold, "messages": if !enabled { "off" } else if status { "status" } else { "advice" }}),
    )
}

pub fn run(args: &[String]) -> i32 {
    let result = (|| {
        let opts = parse(args)?;
        let home = std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .ok_or("HOME is not set")?;
        let path = PathBuf::from(home).join(".tally/quota-warning.json");
        let result = execute(&path, &opts)?;
        if opts.json {
            println!("{result}");
        } else {
            println!(
                "Threshold: {}%\nMessages: {}",
                result["threshold"],
                result["messages"].as_str().unwrap()
            );
        }
        Ok::<(), String>(())
    })();
    match result {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("ty warning: {e}");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Temp(PathBuf);
    impl Temp {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "ty-warning-test-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
        fn file(&self) -> PathBuf {
            self.0.join(".tally/quota-warning.json")
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    fn args(s: &[&str]) -> Vec<String> {
        s.iter().map(|v| v.to_string()).collect()
    }
    #[test]
    fn defaults_read_without_creating_and_updates_preserve_fields() {
        let t = Temp::new();
        let path = t.file();
        assert_eq!(
            execute(&path, &parse(&[]).unwrap()).unwrap(),
            json!({"threshold":15,"messages":"advice"})
        );
        assert!(!path.exists());
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, br#"{"other":{"x":1},"threshold":12}"#).unwrap();
        let opts = parse(&args(&[
            "--threshold",
            "0",
            "--messages",
            "status",
            "--json",
        ]))
        .unwrap();
        assert_eq!(
            execute(&path, &opts).unwrap(),
            json!({"threshold":0,"messages":"status"})
        );
        let doc = load(&path).unwrap();
        assert_eq!(doc["other"], json!({"x":1}));
        assert_eq!(
            execute(&path, &parse(&args(&["--messages", "off"])).unwrap()).unwrap()["messages"],
            "off"
        );
        assert_eq!(load(&path).unwrap()["statusOnly"], true);
        assert_eq!(
            execute(&path, &parse(&args(&["--messages", "advice"])).unwrap()).unwrap()["messages"],
            "advice"
        );
    }
    #[test]
    fn invalid_input_and_corrupt_files_are_refused() {
        for input in [
            &["--threshold", "16"][..],
            &["--threshold", "-1"],
            &["--threshold"],
            &["--messages", "other"],
            &["--json", "--json"],
            &["--unknown"],
        ] {
            assert!(parse(&args(input)).is_err());
        }
        let t = Temp::new();
        let path = t.file();
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        for bad in [
            "{",
            "[]",
            "{\"threshold\":16}",
            "{\"messagesEnabled\":\"true\"}",
        ] {
            fs::write(&path, bad).unwrap();
            assert!(execute(&path, &parse(&args(&["--threshold", "10"])).unwrap()).is_err());
            assert_eq!(fs::read_to_string(&path).unwrap(), bad);
        }
    }
}
