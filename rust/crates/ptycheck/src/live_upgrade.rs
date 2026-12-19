use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, BufRead, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant},
};

fn call(cmd: &mut Command) -> String {
    let o = cmd.output().expect("launch command");
    assert!(
        o.status.success(),
        "command failed: {}",
        String::from_utf8_lossy(&o.stderr)
    );
    String::from_utf8_lossy(&o.stdout).trim().to_string()
}
fn wait(label: &str, f: impl Fn() -> bool) {
    let end = Instant::now() + Duration::from_secs(120);
    while Instant::now() < end {
        if f() {
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    panic!("timed out: {label}");
}
fn script(path: &Path, s: &str) {
    fs::write(path, s).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}
fn text(p: impl AsRef<Path>) -> String {
    fs::read_to_string(p).unwrap_or_default()
}
fn identity(pids: &[u32]) -> BTreeMap<u32, String> {
    let ids = pids
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(",");
    call(Command::new("/bin/ps").args(["-p", &ids, "-o", "pid=,ppid=,pgid=,tty=,lstart="]))
        .lines()
        .map(|s| {
            let (a, b) = s.trim().split_once(' ').unwrap();
            (a.parse().unwrap(), b.trim().to_string())
        })
        .collect()
}
fn state(home: &Path, pid: u32) -> Value {
    serde_json::from_str(&text(
        home.join(format!(".tally/supervisor-state/{pid}.state")),
    ))
    .unwrap_or(Value::Null)
}
fn pids(home: &Path) -> [u32; 4] {
    let read = |f: &str| {
        text(home.join(f))
            .split_whitespace()
            .map(|s| s.parse::<u32>().unwrap())
            .collect::<Vec<_>>()
    };
    let a = read("agent");
    let w = read("worker");
    let n = read("nested");
    assert!(w[1] == a[0] && n[1] == w[0]);
    [a[1], a[0], w[0], n[0]]
}
struct Rig {
    root: PathBuf,
    socket: PathBuf,
    cli: PathBuf,
}
impl Drop for Rig {
    fn drop(&mut self) {
        let _ = Command::new("tmux")
            .arg("-S")
            .arg(&self.socket)
            .arg("kill-server")
            .output();
        if let Err(e) = fs::remove_dir_all(&self.root) {
            eprintln!("fixture cleanup failed at {}: {e}", self.root.display());
        }
    }
}
impl Rig {
    fn tm(&self, args: &[&str]) -> String {
        call(
            Command::new("tmux")
                .args(["-f", "/dev/null", "-S"])
                .arg(&self.socket)
                .args(args)
                .env_clear()
                .env("HOME", &self.root)
                .env("CFFIXED_USER_HOME", &self.root)
                .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin")
                .env("TMPDIR", &self.root)
                .env("TERM", "xterm-256color"),
        )
    }
    fn bundle(&self, version: &str, protocol: bool) -> PathBuf {
        let app = self.root.join(format!("Next-{version}.app"));
        let contents = app.join("Contents");
        let helper = contents.join("Helpers/swift/tally");
        fs::create_dir_all(helper.parent().unwrap()).unwrap();
        fs::copy(&self.cli, &helper).unwrap();
        let proto = if protocol {
            "<key>TallyLiveUpgradeProtocol</key><integer>1</integer>"
        } else {
            ""
        };
        fs::write(contents.join("Info.plist"),format!("<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>ai.jetto.tally.live-test</string><key>CFBundleName</key><string>LiveTest</string><key>CFBundleExecutable</key><string>LiveTest</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>{version}</string><key>CFBundleVersion</key><string>{version}</string><key>TallySupervisorFloor</key><string>0.0.0</string>{proto}</dict></plist>")).unwrap();
        app
    }
    fn swap(&self, v: &str, proto: bool) {
        let app = self.bundle(v, proto);
        fs::rename(
            self.root.join("Live.app"),
            self.root.join(format!("Old-{v}.app")),
        )
        .unwrap();
        fs::rename(app, self.root.join("Live.app")).unwrap();
    }
}
pub fn actor() -> ! {
    let args: Vec<_> = std::env::args().collect();
    if args.iter().any(|v| v == "--version" || v == "-V") {
        println!("codex-cli 0.178.0");
        std::process::exit(0);
    }
    let home = PathBuf::from(std::env::var("HOME").unwrap());
    assert!(
        home.parent()
            .and_then(Path::file_name)
            .and_then(|v| v.to_str())
            .is_some_and(|v| v.starts_with("tally-rust-live-"))
            && home.parent().and_then(Path::parent) == Some(Path::new("/private/tmp"))
            && home.join(".fixture-marker").is_file()
    );
    fs::write(
        home.join("agent"),
        format!("{} {}", std::process::id(), unsafe { libc::getppid() }),
    )
    .unwrap();
    let mut child = Command::new(home.join("bin/worker")).spawn().unwrap();
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(home.join("received"))
            .unwrap();
        writeln!(f, "{line}").unwrap();
        println!("ECHO {line}");
        if home.join("done").exists() {
            break;
        }
    }
    let _ = child.wait();
    std::process::exit(0)
}
pub fn run(cli: &str) -> i32 {
    let root = PathBuf::from(format!(
        "/private/tmp/tally-rust-live-{}",
        std::process::id()
    ));
    fs::create_dir(&root).unwrap();
    let r = Rig {
        socket: root.join("tmux.sock"),
        root,
        cli: fs::canonicalize(cli).unwrap(),
    };
    fs::rename(r.bundle("0.85.154", true), r.root.join("Live.app")).unwrap();
    let exe = std::env::current_exe().unwrap();
    let now = call(Command::new("/bin/date").args(["-u", "+%Y-%m-%dT%H:%M:%SZ"]));
    let mut sessions = Vec::new();
    for name in ["claude", "codex"] {
        let h = r.root.join(name);
        for x in ["bin", "Work", ".tally"] {
            fs::create_dir_all(h.join(x)).unwrap();
        }
        fs::write(h.join(".tally/snapshot.json"),json!({"version":2,"generatedAt":now,"accounts":[{"id":format!("{name}:Work"),"provider":name,"label":"Work","launchHome":h.join("Work"),"sessionRemaining":90,"weeklyRemaining":90,"isStale":false}]}).to_string()).unwrap();
        script(&h.join("bin/task"),"#!/bin/sh\nprintf '%s %s\\n' \"$$\" \"$PPID\" > \"$HOME/nested\"\ntrap 'echo term >> \"$HOME/signal\"; exit 143' HUP TERM INT\nwhile [ ! -f \"$HOME/done\" ]; do echo beat >> \"$HOME/beats\"; sleep 1; done\n");
        script(&h.join("bin/worker"),"#!/bin/sh\nprintf '%s %s\\n' \"$$\" \"$PPID\" > \"$HOME/worker\"\ntrap 'echo term >> \"$HOME/signal\"; exit 143' HUP TERM INT\n\"$HOME/bin/task\" & wait\n");
        fs::write(h.join(".fixture-marker"), "fixture").unwrap();
        script(
            &h.join("bin").join(name),
            &format!("#!/bin/sh\nexec \"{}\" live-agent \"$@\"\n", exe.display()),
        );
        let hs = h.to_str().unwrap();
        let path = format!("{hs}/bin:/usr/bin:/bin:/opt/homebrew/bin");
        let helper = r.root.join("Live.app/Contents/Helpers/swift/tally");
        r.tm(&[
            "new-session",
            "-d",
            "-s",
            name,
            "-x",
            "140",
            "-y",
            "44",
            "-c",
            hs,
            "/usr/bin/env",
            &format!("HOME={hs}"),
            &format!("CFFIXED_USER_HOME={hs}"),
            &format!("TMPDIR={hs}/"),
            "TERM=screen-256color",
            &format!("PATH={path}"),
            helper.to_str().unwrap(),
            name,
            "--new",
        ]);
        wait("mock startup", || {
            ["agent", "worker", "nested", "beats"]
                .iter()
                .all(|x| h.join(x).exists())
        });
        let ids = pids(&h);
        assert!(ids.iter().all(|id| *id > 1));
        let base = identity(&ids);
        assert_eq!(base.len(), 4);
        wait("initial state", || {
            state(&h, ids[0])["supervisorVersion"] == "0.85.154"
        });
        sessions.push((name, h, ids, base));
    }
    r.swap("0.85.154.1", false);
    std::thread::sleep(Duration::from_secs(12));
    for (_, h, ids, base) in &sessions {
        assert_eq!(state(h, ids[0])["supervisorVersion"], "0.85.154");
        assert_eq!(&identity(ids), base);
        assert!(!h.join("signal").exists());
    }
    println!("PASS incompatible bundle");
    for (_, h, _, _) in &sessions {
        fs::write(h.join(".tally/self-update.json"), "{\"routine\":false}").unwrap();
    }
    r.swap("0.85.154.2", true);
    std::thread::sleep(Duration::from_secs(9));
    for (_, h, ids, base) in &sessions {
        assert_eq!(state(h, ids[0])["supervisorVersion"], "0.85.154");
        assert_eq!(&identity(ids), base);
        assert!(!h.join("signal").exists());
        fs::write(
            h.join(".tally/self-update.json"),
            "{\"routine\":true,\"shadow\":false}",
        )
        .unwrap();
    }
    println!("PASS paused updates");
    for v in ["0.85.155", "0.85.156"] {
        let before: Vec<_> = sessions
            .iter()
            .map(|(_, h, _, _)| text(h.join("beats")).lines().count())
            .collect();
        r.swap(v, true);
        for (idx, (name, h, ids, base)) in sessions.iter().enumerate() {
            wait("adoption", || state(h, ids[0])["supervisorVersion"] == v);
            assert_eq!(&identity(ids), base);
            assert!(state(h, ids[0])["liveUpgradeStart"].is_number());
            assert!(text(h.join("beats")).lines().count() > before[idx]);
            assert!(!h.join("signal").exists() && !h.join("received").exists());
            let cmd =
                call(Command::new("/bin/ps").args(["-p", &ids[0].to_string(), "-o", "command="]));
            assert!(cmd.contains("__tally-live-adopt"));
            let token = format!("{name}-{v}");
            r.tm(&["send-keys", "-t", &format!("{name}:"), &token, "Enter"]);
            wait("input", || text(h.join("received")).trim() == token);
            assert_eq!(text(h.join("received")).trim(), token);
            fs::remove_file(h.join("received")).unwrap();
            wait("output", || {
                r.tm(&["capture-pane", "-p", "-t", &format!("{name}:")])
                    .contains(&format!("ECHO {token}"))
            });
            println!("PASS {name} {v} same process and tty");
        }
    }
    for (name, h, _, _) in &sessions {
        fs::write(h.join("done"), "").unwrap();
        r.tm(&["send-keys", "-t", &format!("{name}:"), "finish", "Enter"]);
    }
    // Let the supervisors finish writing their exit records before dropping
    // the temporary homes. Closing tmux first would race those final writes.
    wait("fixture shutdown", || {
        !Command::new("tmux")
            .arg("-S")
            .arg(&r.socket)
            .arg("has-session")
            .env_remove("TMUX")
            .output()
            .unwrap()
            .status
            .success()
    });
    for (_, h, _, _) in &sessions {
        assert_eq!(text(h.join("received")).trim(), "finish");
        assert!(!h.join("signal").exists());
    }
    0
}
