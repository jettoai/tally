//! Local, request-specific wait records. No message content is persisted.
use serde_json::{json, Value};
use std::{
    ffi::{CString, OsString},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        io::{AsRawFd, FromRawFd},
    },
    path::PathBuf,
    time::{Duration, Instant},
};

pub const HELP: &str = "Usage: ty wait <request-id> [--timeout SECONDS] [--json]\nWait for this request's recorded completion. Queued or unconfirmed does not mean read.";
fn err(s: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, s)
}
fn uuid(s: &str) -> bool {
    s.len() == 36
        && s.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
fn random_id() -> io::Result<String> {
    let mut b = [0u8; 16];
    File::open("/dev/urandom")?.read_exact(&mut b)?;
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    Ok(format!("{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
}
fn dir() -> io::Result<File> {
    let home = PathBuf::from(std::env::var_os("HOME").ok_or_else(|| err("HOME missing"))?);
    let tally = home.join(".tally");
    match fs::create_dir(&tally) {
        Ok(()) => fs::set_permissions(&tally, fs::Permissions::from_mode(0o700))?,
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
        Err(e) => return Err(e),
    }
    let parent = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(tally)?;
    // Creation via the held parent descriptor prevents a symlink swap in the parent path.
    let n = CString::new("ty-requests").unwrap();
    let rc = unsafe { libc::mkdirat(parent.as_raw_fd(), n.as_ptr(), 0o700) };
    if rc != 0 {
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::AlreadyExists {
            return Err(e);
        }
    }
    let fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            n.as_ptr(),
            libc::O_NOFOLLOW | libc::O_DIRECTORY,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let d = unsafe { File::from_raw_fd(fd) };
    let meta = d.metadata()?;
    use std::os::unix::fs::MetadataExt;
    if meta.mode() & 0o077 != 0 {
        return Err(err("insecure request directory permissions"));
    }
    Ok(d)
}
fn read(d: &File, id: &str) -> io::Result<Value> {
    if !uuid(id) {
        return Err(err("invalid request ID"));
    }
    let n = CString::new(id).unwrap();
    let fd = unsafe {
        libc::openat(
            d.as_raw_fd(),
            n.as_ptr(),
            libc::O_NOFOLLOW | libc::O_RDONLY | libc::O_NONBLOCK,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let f = unsafe { File::from_raw_fd(fd) };
    let m = f.metadata()?;
    use std::os::unix::fs::MetadataExt;
    if !m.is_file() || m.mode() & 0o077 != 0 || m.len() > 16384 {
        return Err(err("invalid request record"));
    }
    serde_json::from_reader(f).map_err(|_| err("invalid request record"))
}
fn write(d: &File, id: &str, v: &Value, create: bool) -> io::Result<()> {
    if !uuid(id) {
        return Err(err("invalid request ID"));
    }
    let tmp = random_id()?;
    let t = CString::new(tmp).unwrap();
    let n = CString::new(id).unwrap(); // O_WRONLY | O_CREAT | O_EXCL
    let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW;
    let fd = unsafe { libc::openat(d.as_raw_fd(), t.as_ptr(), flags, 0o600) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut f = unsafe { File::from_raw_fd(fd) };
    let result = (|| {
        serde_json::to_writer(&mut f, v).map_err(io::Error::other)?;
        f.flush()?;
        f.sync_all()?;
        if create {
            // Link atomically so an existing request is never overwritten.
            if unsafe { libc::linkat(d.as_raw_fd(), t.as_ptr(), d.as_raw_fd(), n.as_ptr(), 0) } != 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        } else if unsafe { libc::renameat(d.as_raw_fd(), t.as_ptr(), d.as_raw_fd(), n.as_ptr()) }
            != 0
        {
            Err(io::Error::last_os_error())
        } else {
            Ok(())
        }
    })();
    unsafe { libc::unlinkat(d.as_raw_fd(), t.as_ptr(), 0) };
    result
}
fn sanitized(id: &str, doc: &Value, exit: i32) -> Value {
    let mut out = json!({"requestId":id,"exit":exit});
    if doc.get("error").is_some_and(|v| !v.is_null()) {
        out["error"] = json!({});
    }
    if let Some(b) = doc
        .get("requestId")
        .and_then(Value::as_str)
        .filter(|x| uuid(x))
    {
        if b != id {
            out["backendRequestId"] = json!(b)
        }
    }
    for (object, fields) in [
        ("target", &["address", "provider"][..]),
        ("transport", &["kind", "state", "written"][..]),
        ("receipt", &["state"][..]),
        ("completion", &["state", "reason", "phase", "blockedOn"][..]),
        ("error", &["kind"][..]),
    ] {
        for field in fields {
            if let Some(v) = doc
                .get(object)
                .and_then(|x| x.get(*field))
                .and_then(Value::as_str)
            {
                // Restrict values to status/identifier characters, never arbitrary text or paths.
                if v.len() <= 128
                    && !v.is_empty()
                    && v.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._:-@".contains(&b))
                {
                    out[object][*field] = json!(v);
                }
            }
        }
    }
    out
}
pub fn begin() -> io::Result<String> {
    let d = dir()?;
    for _ in 0..8 {
        let id = random_id()?;
        match write(&d, &id, &json!({"requestId":id,"status":"pending"}), true) {
            Ok(()) => return Ok(id),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(err("cannot allocate request ID"))
}
pub fn finish(id: &str, doc: &Value, exit: i32) -> io::Result<()> {
    let d = dir()?;
    let old = read(&d, id)?;
    if old["requestId"] != id || old["status"] != "pending" {
        return Err(err("request is not pending"));
    }
    write(&d, id, &sanitized(id, doc, exit), false)
}
pub fn record(doc: &Value, exit: i32) -> io::Result<()> {
    let id = doc
        .get("requestId")
        .and_then(Value::as_str)
        .filter(|s| uuid(s))
        .ok_or_else(|| err("missing UUID request ID"))?;
    let d = dir()?;
    write(&d, id, &sanitized(id, doc, exit), true)
}
fn run(args: &[OsString]) -> (Value, i32) {
    let mut id = None;
    let mut timeout = 30u64;
    let mut seen_timeout = false;
    let mut seen_json = false;
    let mut i = 0;
    while i < args.len() {
        let a = args[i].to_string_lossy();
        match a.as_ref() {
            "--json" if !seen_json => seen_json = true,
            "--timeout" if !seen_timeout => {
                seen_timeout = true;
                i += 1;
                match args
                    .get(i)
                    .and_then(|s| s.to_str())
                    .and_then(|s| s.parse::<u64>().ok())
                {
                    Some(n) if n <= 86400 => timeout = n,
                    _ => return (json!({"state":"invalid_arguments"}), 2),
                }
            }
            _ if !a.starts_with('-') && id.is_none() => id = Some(a.to_string()),
            _ => return (json!({"state":"invalid_arguments"}), 2),
        }
        i += 1;
    }
    let id = match id.filter(|x| uuid(x)) {
        Some(s) => s,
        None => return (json!({"state":"invalid_arguments"}), 2),
    };
    let d = match dir() {
        Ok(d) => d,
        Err(_) => return (json!({"requestId":id,"state":"unconfirmed"}), 1),
    };
    let start = Instant::now();
    loop {
        match read(&d, &id) {
            Ok(v) if v["requestId"] == id && v["status"] == "pending" => {
                if start.elapsed() >= Duration::from_secs(timeout) {
                    return (json!({"requestId":id,"state":"timed_out"}), 124);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            Ok(v) if v["requestId"] == id => {
                let success = v["completion"]["state"] == "completed"
                    && v["exit"] == 0
                    && v["error"].is_null();
                let code = v["exit"]
                    .as_i64()
                    .filter(|n| (1..=255).contains(n))
                    .unwrap_or(1) as i32;
                return (v, if success { 0 } else { code });
            }
            _ => return (json!({"requestId":id,"state":"unconfirmed"}), 1),
        }
    }
}
pub fn wait(args: &[OsString]) -> ! {
    let (v, exit) = run(args);
    if args.iter().any(|s| s == "--json") {
        println!("{}", v)
    } else {
        let state = v["error"]["kind"]
            .as_str()
            .or_else(|| {
                v["completion"]["state"]
                    .as_str()
                    .filter(|s| *s != "not_requested")
            })
            .or_else(|| v["receipt"]["state"].as_str())
            .or_else(|| v["state"].as_str())
            .unwrap_or("unconfirmed");
        if exit == 2 {
            eprintln!("{HELP}");
            std::process::exit(2);
        }
        println!(
            "Request {}  {}  receipt {}",
            v["requestId"].as_str().unwrap_or("?"),
            state,
            v["receipt"]["state"].as_str().unwrap_or("unknown")
        )
    }
    std::process::exit(exit)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn records_are_atomic_private_and_sanitized() {
        let path = std::env::temp_dir().join(format!("ty-test-{}", random_id().unwrap()));
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        let d = File::open(&path).unwrap();
        let id = random_id().unwrap();
        let doc = json!({"requestId":random_id().unwrap(), "completion":{"state":"completed", "answer":"secret"}, "target":{"address":"claude:123", "path":"/secret"}, "error":{"kind":"refused", "message":"private"}});
        write(&d, &id, &sanitized(&id, &doc, 0), true).unwrap();
        let saved = read(&d, &id).unwrap();
        assert_eq!(saved["completion"]["state"], "completed");
        assert!(saved.to_string().find("secret").is_none());
        assert!(saved["backendRequestId"].is_string());
        assert!(write(&d, &id, &saved, true).is_err());
        assert!(read(&d, "../bad").is_err());
        let other = random_id().unwrap();
        std::os::unix::fs::symlink(&id, path.join(&other)).unwrap();
        assert!(read(&d, &other).is_err());
        fs::remove_dir_all(path).unwrap();
    }
}
