//! `tally read` and `tally wait-text` against a real tmux and a fake provider that prints and then
//! reads stdin into a file. Every tmux call of the reader goes through a wrapper that logs it (and
//! can hold a capture, hang it, or flood it), so the tests can say what was and was not run.
mod common;
use common::*;
use serde_json::Value;
use std::path::PathBuf;
use std::sync::Once;
use std::time::{Duration, Instant};
use tally_terminal_host::binding;
use tally_terminal_host::observe::{run, Output, Resolution};

const SUP_START: &str = "start-1";

/// A provider that prints `body`, then keeps every byte typed at it in `<pid file>.in`.
fn provider(body: &str) -> String {
    format!("{body}\nexec cat > \"$1.in\"")
}

/// `$TALLY_TMUX` names this wrapper for the whole test binary. A tmux call the reader makes starts
/// with `-N`; those are logged as `<seconds> <args>` in `<socket>.argv`. `<socket>.hook` holds a
/// capture after it printed until `<socket>.proceed` exists (and creates `<socket>.captured`),
/// `.linger` closes its output and then takes 0.4 s to exit, `.hang` never answers a capture, `.huge` answers one with 9 MB, `.flood` follows every row of a capture with 16 KB of escape sequences (more than a pipe holds).
fn install_wrapper() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let real = tally_terminal_host::tmux::find().expect("these tests need tmux");
        let path = std::env::temp_dir().join(format!("obs-wrap-{}.sh", std::process::id()));
        let script = format!(
            r#"#!/bin/sh
sock=""; prev=""
for a in "$@"; do [ "$prev" = "-S" ] && [ -z "$sock" ] && sock="$a"; prev="$a"; done
real="{}"
if [ "$1" = "-N" ] && [ -n "$sock" ]; then
  printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$*" >> "$sock.argv"
  case " $* " in *" capture-pane "*)
    [ -f "$sock.hang" ] && exec sleep 30
    if [ -f "$sock.linger" ]; then
      "$real" "$@"; rc=$?
      exec 1>&-
      sleep 0.4
      exit $rc
    fi
    if [ -f "$sock.huge" ]; then
      head -c 9000000 /dev/zero | tr '\000' x
      exit 0
    fi
    if [ -f "$sock.flood" ]; then
      pad=$(printf '\033[0m%.0s' $(seq 1 4000))
      "$real" "$@" | while IFS= read -r l; do printf '%s%s\n' "$l" "$pad"; done
      exit 0
    fi
    if [ -f "$sock.hook" ]; then
      "$real" "$@"; rc=$?
      : > "$sock.captured"
      while [ ! -f "$sock.proceed" ]; do sleep 0.02; done
      exit $rc
    fi
  esac
fi
exec "$real" "$@"
"#,
            real.display()
        );
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        std::env::set_var("TALLY_TMUX", &path);
    });
}

fn start(provider_body: &str) -> Window {
    install_wrapper();
    let w = Window::start("obs", &provider(provider_body));
    assert!(w.publish(SUP_START));
    w
}

fn ctl(w: &Window, name: &str) -> PathBuf {
    PathBuf::from(format!("{}.{name}", w.socket.display()))
}

fn log(w: &Window) -> Vec<String> {
    std::fs::read_to_string(ctl(w, "argv")).map(|s| s.lines().map(String::from).collect()).unwrap_or_default()
}

fn captures(w: &Window) -> usize {
    log(w).iter().filter(|l| l.contains(" capture-pane ")).count()
}

fn typed(w: &Window) -> u64 {
    std::fs::metadata(format!("{}.in", w.pid_file.display())).map_or(0, |m| m.len())
}

fn resolution(w: &Window) -> Resolution {
    Resolution { supervisor_pid: w.child_pid(), supervisor_start: SUP_START.into(), refusal: None }
}

fn args(rest: &[&str]) -> Vec<String> {
    ["--target", "t7"].iter().chain(rest).map(|s| s.to_string()).collect()
}

fn go(w: &Window, verb: &str, rest: &[&str]) -> Output {
    let o = run(verb, &args(rest), &w.state_dir, &w.hosts(), resolution(w));
    if o.exit_code == 1 {
        eprintln!("observation_failed on {verb} {rest:?}: {}{}", o.stdout, o.stderr);
    }
    o
}

/// A read, repeated while it ran out of its 2 s budget or took that long (a loaded machine) and for at
/// most 30 s in all: a regression that makes the read fail or stay slow every time still ends red.
/// Returns the last read and how long that one took.
fn read_past_a_busy_machine(w: &Window) -> (Output, Duration) {
    let end = Instant::now() + Duration::from_secs(30);
    loop {
        let began = Instant::now();
        let o = go(w, "read", &["--json"]);
        let took = began.elapsed();
        let busy = o.stdout.contains("did not answer") || took >= Duration::from_secs(2);
        if !busy || Instant::now() >= end {
            return (o, took);
        }
    }
}

fn doc(o: &Output) -> Value {
    assert_eq!(o.stdout.trim_end().lines().count(), 1, "stdout is exactly one document: {:?}", o.stdout);
    serde_json::from_str(&o.stdout).unwrap()
}

fn lines(v: &Value, key: &str) -> Vec<String> {
    v[key].as_array().unwrap().iter().map(|r| r.as_str().unwrap().to_string()).collect()
}

fn on_screen(w: &Window, text: &str) -> bool {
    let out = tmux_cmd(&w.socket).args(["capture-pane", "-p", "-t", &w.pane_id]).output().unwrap();
    String::from_utf8_lossy(&out.stdout).contains(text)
}

fn wait_on_screen(w: &Window, text: &str) {
    wait_for(text, || on_screen(w, text));
}

/// What reading must leave exactly as it found it.
#[derive(PartialEq, Debug)]
struct Untouched {
    attached: u32,
    size: String,
    buffers: String,
}

fn untouched(w: &Window) -> Untouched {
    let buffers = tmux_cmd(&w.socket).arg("list-buffers").output().unwrap();
    Untouched {
        attached: w.attached(),
        size: w.query("#{pane_width}x#{pane_height}"),
        buffers: String::from_utf8_lossy(&buffers.stdout).into_owned(),
    }
}

/// Every call the reader made was one of its two queries on this socket and this pane, and not a
/// byte was typed at the provider.
fn only_reading(w: &Window) {
    let sock = w.socket.display().to_string();
    assert!(log(w).iter().any(|l| l.contains(" capture-pane ")), "the wrapper saw no capture: its log is not wired");
    for l in log(w) {
        let rest = l.split_once(' ').unwrap().1;
        let ok = [("display-message -p -t %0 "), ("capture-pane -p -t %0 ")]
            .iter()
            .any(|q| rest.starts_with(&format!("-N -u -S {sock} {q}")));
        assert!(ok, "unexpected tmux call: {l}");
    }
    assert_eq!(typed(w), 0, "reading typed at the provider");
}

#[test]
fn two_servers_with_the_same_pane_id_each_read_their_own_pane_not_the_selected_one() {
    install_wrapper();
    let home = scratch("same");
    let a = Window::start_in(&home, &provider("echo ONLY_T7"));
    let b = Window::start_in(&home, &provider("echo ONLY_T8"));
    assert!(a.publish(SUP_START) && b.publish(SUP_START));
    assert_eq!((a.pane_id.as_str(), b.pane_id.as_str()), ("%0", "%0"));
    // The window t7 has selected is another one, running OTHER_PANE.
    assert!(tmux_cmd(&a.socket).args(["new-window", "-d", "--", "/bin/sh", "-c", "echo OTHER_PANE; sleep 600"]).status().unwrap().success());
    assert!(tmux_cmd(&a.socket).args(["select-window", "-t", ":1"]).status().unwrap().success());
    wait_on_screen(&a, "ONLY_T7");
    wait_on_screen(&b, "ONLY_T8");
    let o = go(&a, "read", &["--json"]);
    assert_eq!(o.exit_code, 0, "{}", o.stderr);
    let screen = lines(&doc(&o), "screen").join("\n");
    assert!(screen.contains("ONLY_T7") && !screen.contains("ONLY_T8") && !screen.contains("OTHER_PANE"), "{screen}");
    let o = go(&b, "read", &["--json"]);
    assert!(lines(&doc(&o), "screen").join("\n").contains("ONLY_T8"));
    only_reading(&a);
}

#[test]
fn a_server_restarted_on_the_same_socket_with_the_same_ids_is_stale_and_nothing_is_captured() {
    let w = start("echo OLD_SERVER");
    wait_on_screen(&w, "OLD_SERVER");
    let session = binding::read(&w.state_dir, w.child_pid(), SUP_START).unwrap().session;
    w.kill_server();
    wait_for("the old server to go", || !w.socket.exists() || tally_terminal_host::tmux::probe(&w.socket, &w.pane_id).is_err());
    let made = tmux_cmd(&w.socket)
        .args(["-f", "/dev/null", "new-session", "-d", "-s", &session, "--", "/bin/sh", "-c", "echo REUSED_PANE; sleep 600"])
        .status()
        .unwrap();
    assert!(made.success());
    assert_eq!(w.query("#{pane_id}"), "%0");
    for (verb, rest) in [("read", vec!["--json"]), ("wait-text", vec!["--json", "--timeout", "1", "--", "REUSED_PANE"])] {
        let o = go(&w, verb, &rest);
        assert_eq!(o.exit_code, 4, "{verb}: {}", o.stdout);
        let v = doc(&o);
        assert_eq!(v["state"], "stale_target");
        assert!(!o.stdout.contains("REUSED_PANE"), "{verb}: {}", o.stdout);
    }
    assert!(log(&w).iter().any(|l| l.contains(" display-message ")), "the wrapper saw no call: its log is not wired");
    assert_eq!(captures(&w), 0, "no capture may run against a server that is not the published one");
}

#[test]
fn a_pane_replaced_after_the_capture_returns_nothing_it_captured() {
    for verb in ["read", "wait-text"] {
        let w = start("echo DO_NOT_RETURN");
        wait_on_screen(&w, "DO_NOT_RETURN");
        std::fs::write(ctl(&w, "hook"), "").unwrap();
        let (socket, captured, proceed) = (w.socket.clone(), ctl(&w, "captured"), ctl(&w, "proceed"));
        let swapper = std::thread::spawn(move || {
            wait_for("the capture to be held", || captured.exists());
            let r = tmux_cmd(&socket).args(["respawn-pane", "-k", "-t", "%0", "--", "/bin/sh", "-c", "echo SWAPPED; sleep 600"]).output().unwrap();
            assert!(r.status.success(), "respawn-pane: {}", String::from_utf8_lossy(&r.stderr));
            std::fs::write(proceed, "").unwrap();
        });
        let rest: Vec<&str> = if verb == "read" { vec!["--json"] } else { vec!["--json", "--timeout", "10", "--", "DO_NOT_RETURN"] };
        let o = go(&w, verb, &rest);
        swapper.join().unwrap();
        assert_eq!(o.exit_code, 4, "{verb}: {}", o.stdout);
        let v = doc(&o);
        assert_eq!(v["state"], "stale_target");
        for key in ["screen", "history", "line"] {
            assert!(v.get(key).is_none(), "{verb}: {key} present in {v}");
        }
        assert!(!o.stdout.contains("DO_NOT_RETURN"), "{verb}: {}", o.stdout);
    }
}

#[test]
fn the_alternate_screen_is_read_without_history_and_history_returns_after_it_ends() {
    let w = start(
        "seq 1 60 | sed 's/^/MAIN_OLD /'\nprintf '\\033[?1049h\\033[HALT_NOW\\n'\n\
         while [ ! -f \"$1.leave\" ]; do sleep 0.1; done\nprintf '\\033[?1049l'",
    );
    wait_on_screen(&w, "ALT_NOW");
    let before = untouched(&w);
    let o = go(&w, "read", &["--json", "--history", "800"]);
    let v = doc(&o);
    assert_eq!(o.exit_code, 0);
    assert!(lines(&v, "screen").join("\n").contains("ALT_NOW"));
    assert_eq!((v["history"].as_array().unwrap().len(), &v["historyAvailable"]), (0, &Value::Bool(false)));
    let o = go(&w, "wait-text", &["--json", "--timeout", "5", "--", "ALT_NOW"]);
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (0, Value::from("matched")));
    std::fs::write(format!("{}.leave", w.pid_file.display()), "").unwrap();
    wait_for("the alternate screen to end", || !on_screen(&w, "ALT_NOW"));
    let v = doc(&go(&w, "read", &["--json", "--history", "800"]));
    assert_eq!(v["historyAvailable"], true);
    assert!(lines(&v, "history").iter().any(|r| r == "MAIN_OLD 1"), "{v}");
    assert_eq!(untouched(&w), before);
    only_reading(&w);
}

#[test]
fn a_very_long_cjk_screen_is_cut_whole_and_clean_and_a_needle_may_be_256_bytes_not_257() {
    let row = "畫".repeat(240);
    let w = start(
        "row=$(printf '畫%.0s' $(seq 1 240))\nfor i in $(seq 1 150); do echo \"$row\"; done\n\
         printf '\\033[31mRED\\033[0m \\033]0;HIDDEN_OSC\\007 \\377\\376 tail\\n'\nprintf '畫面標記'"
    );
    assert!(tmux_cmd(&w.socket).args(["resize-window", "-t", &w.session, "-x", "500", "-y", "100"]).status().unwrap().success());
    wait_on_screen(&w, "畫面標記");
    let o = go(&w, "read", &["--json", "--history", "800"]);
    assert_eq!(o.exit_code, 0, "{}", o.stderr);
    let v = doc(&o);
    let (screen, history) = (lines(&v, "screen"), lines(&v, "history"));
    let total: usize = screen.iter().chain(&history).map(|r| r.len() + 1).sum();
    assert!(total <= 65_536 && screen.len() <= 200 && history.len() <= 800, "{total} {} {}", screen.len(), history.len());
    assert_eq!(v["truncated"], true);
    assert!(screen.last().unwrap().contains("畫面標記"), "the marker row is the bottom one");
    let all = o.stdout.clone();
    assert!(!all.contains('\u{1b}') && !all.contains("HIDDEN_OSC") && !all.contains("\\u001b"), "{all}");
    assert!(screen.iter().any(|r| r.contains("RED") && r.contains("tail")));
    assert!(row.len() * 2 > 400);
    // The plain form is valid UTF-8 as well and carries the marker.
    let plain = go(&w, "read", &[]);
    assert!(plain.stdout.contains("畫面標記") && plain.exit_code == 0);
    let long = "a".repeat(256);
    assert_eq!(go(&w, "wait-text", &["--timeout", "1", "--", &long]).exit_code, 124);
    let over = go(&w, "wait-text", &["--timeout", "1", "--", &format!("{long}a")]);
    assert_eq!(over.exit_code, 2, "{}", over.stderr);
    only_reading(&w);
}

#[test]
fn scrollback_is_never_a_hit_for_wait_text_but_read_history_returns_it() {
    let w = start("echo OLD_ONLY\nseq 1 60");
    wait_on_screen(&w, "60");
    let before = untouched(&w);
    let v = doc(&go(&w, "read", &["--json", "--history", "800"]));
    assert!(lines(&v, "history").iter().any(|r| r == "OLD_ONLY"), "{v}");
    assert!(!lines(&v, "screen").iter().any(|r| r.contains("OLD_ONLY")));
    let o = go(&w, "wait-text", &["--json", "--timeout", "1", "--", "OLD_ONLY"]);
    assert_eq!(o.exit_code, 124, "{}", o.stdout);
    let v = doc(&o);
    assert_eq!(v["state"], "timed_out");
    assert!(v.get("line").is_none());
    assert_eq!(untouched(&w), before);
    only_reading(&w);
}

#[test]
fn a_window_whose_viewer_closed_is_still_read_and_reading_attaches_nobody() {
    let w = start("echo STILL_HERE");
    wait_on_screen(&w, "STILL_HERE");
    let argv: Vec<String> =
        [tmux_bin().to_string_lossy().into_owned(), "-S".into(), w.socket.display().to_string(), "attach-session".into(), "-t".into(), w.session.clone()].to_vec();
    let mut client = w.attach_client(&argv);
    w.detach_all();
    client.wait_exit();
    assert_eq!(w.attached(), 0);
    let (pane_pid, pane) = (w.query("#{pane_pid}"), w.query("#{pane_id}"));
    let before = untouched(&w);
    let o = go(&w, "read", &["--json"]);
    let v = doc(&o);
    assert_eq!((o.exit_code, v["source"].as_str()), (0, Some("tally_tmux")));
    assert!(lines(&v, "screen").join("\n").contains("STILL_HERE"));
    let o = go(&w, "wait-text", &["--json", "--timeout", "3", "--", "STILL_HERE"]);
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (0, Value::from("matched")));
    assert_eq!((w.attached(), w.query("#{pane_pid}"), w.query("#{pane_id}")), (0, pane_pid, pane));
    assert_eq!(untouched(&w), before);
    only_reading(&w);
}

#[test]
fn an_ordinary_terminal_and_an_external_tmux_are_unsupported_and_no_tmux_runs() {
    install_wrapper();
    let home = scratch("tty");
    let hosts = tally_terminal_host::launch::hosts_dir(&home);
    std::fs::create_dir_all(&hosts).unwrap();
    let nobody = || Resolution { supervisor_pid: 4242, supervisor_start: SUP_START.into(), refusal: None };
    // An ordinary terminal: no sidecar at all.
    for (verb, rest) in [("read", vec!["--json"]), ("wait-text", vec!["--json", "--timeout", "1", "--", "x"])] {
        let o = run(verb, &args(&rest), &home, &hosts, nobody());
        assert_eq!(o.exit_code, 7, "{}", o.stdout);
        let v = doc(&o);
        assert_eq!((v["state"].as_str(), v["source"].is_null()), (Some("unsupported_host"), true));
    }
    // The user's own tmux: alive, but its socket is not under the hosts directory, so a sidecar that
    // names it is not one of ours.
    let own = home.join("own.sock");
    assert!(tmux_cmd(&own).args(["-f", "/dev/null", "new-session", "-d", "-s", "mine", "--", "/bin/sh", "-c", "echo EXTERNAL; sleep 600"]).status().unwrap().success());
    let b = binding::Binding {
        version: binding::VERSION,
        supervisor_pid: 4242,
        supervisor_start: SUP_START.into(),
        socket: own.display().to_string(),
        server_pid: 1,
        server_start: "1".into(),
        session: "mine".into(),
        pane_id: "%0".into(),
        pane_pid: 1,
        host: tally_terminal_host::host::HostKind::UserTmux,
        pane_tty: None,
    };
    binding::write(&home, &b).unwrap();
    let o = run("read", &args(&["--json"]), &home, &hosts, nobody());
    let _ = tmux_cmd(&own).arg("kill-server").output();
    assert_eq!(o.exit_code, 7, "{}", o.stdout);
    assert!(!o.stdout.contains("EXTERNAL"));
    assert!(!PathBuf::from(format!("{}.argv", own.display())).exists(), "tmux was run against the external server");
}

#[test]
fn the_first_sample_can_match_and_a_wait_takes_at_most_six_samples_in_three_seconds() {
    let w = start("echo 'Case[1] here'");
    wait_on_screen(&w, "Case[1]");
    let began = Instant::now();
    let o = go(&w, "wait-text", &["--json", "--timeout", "5", "--", "Case[1]"]);
    let v = doc(&o);
    assert_eq!((o.exit_code, v["state"].as_str(), v["line"].as_u64()), (0, Some("matched"), Some(1)));
    assert!(began.elapsed() < Duration::from_millis(1500) && v["elapsedMs"].as_u64().unwrap() < 1500);
    let plain = go(&w, "wait-text", &["--timeout", "5", "--", "Case[1]"]);
    assert_eq!((plain.exit_code, plain.stdout.as_str()), (0, "1\n"));
    // Case matters: the lower-case spelling is not on the screen, so this waits out its second.
    let third = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
    let o = go(&w, "wait-text", &["--json", "--timeout", "3", "--", "case[1]"]);
    assert_eq!(o.exit_code, 124);
    let v = doc(&o);
    assert!(v["elapsedMs"].as_u64().unwrap() >= 2900 && v["capturedAt"].is_u64(), "{v}");
    // A sample starts at the display-message that does not follow a capture.
    let entries: Vec<(f64, bool)> = log(&w)
        .iter()
        .map(|l| {
            let (ts, rest) = l.split_once(' ').unwrap();
            (ts.parse().unwrap(), rest.contains(" capture-pane "))
        })
        .collect();
    let mut starts = Vec::new();
    for (i, (ts, capture)) in entries.iter().enumerate() {
        if !capture && (i == 0 || !entries[i - 1].1) {
            starts.push(*ts);
        }
    }
    // The last wait ran for 3 seconds: at most 6 samples. Count, not spacing: a loaded machine only
    // makes a reading take longer (fewer samples), while a sampler that is too fast takes more.
    let tail: Vec<f64> = starts.into_iter().filter(|t| *t >= third - 0.002).collect();
    assert!((2..=6).contains(&tail.len()), "{tail:?}");
    only_reading(&w);
}

#[test]
fn a_big_reply_still_completes_a_hung_client_is_reaped_and_a_deleted_socket_is_stale() {
    let w = start("echo FLOOD_MARK");
    wait_on_screen(&w, "FLOOD_MARK");
    std::fs::write(ctl(&w, "flood"), "").unwrap();
    let o = go(&w, "read", &["--json"]);
    assert_eq!(o.exit_code, 0, "{}", &o.stdout[..o.stdout.len().min(300)]);
    let screen = lines(&doc(&o), "screen");
    assert!(screen[0] == "FLOOD_MARK" && screen.len() == 24, "{} rows, first {:?}", screen.len(), screen[0].chars().take(40).collect::<String>());
    std::fs::remove_file(ctl(&w, "flood")).unwrap();

    // A client that has finished printing and closed its output, but has not exited yet.
    std::fs::write(ctl(&w, "linger"), "").unwrap();
    let (o, _) = read_past_a_busy_machine(&w);
    assert_eq!(o.exit_code, 0, "{}", o.stdout);
    std::fs::remove_file(ctl(&w, "linger")).unwrap();

    std::fs::write(ctl(&w, "huge"), "").unwrap();
    let (o, took) = read_past_a_busy_machine(&w);
    assert_eq!(o.exit_code, 1, "{}", o.stdout);
    let v = doc(&o);
    assert!(v["reason"].as_str().unwrap().contains("larger") && v.get("screen").is_none(), "{v}");
    assert!(took < Duration::from_secs(2), "{took:?}");
    std::fs::remove_file(ctl(&w, "huge")).unwrap();

    std::fs::write(ctl(&w, "hang"), "").unwrap();
    let began = Instant::now();
    let o = go(&w, "wait-text", &["--json", "--timeout", "60", "--", "NEVER"]);
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (1, Value::from("observation_failed")), "{}", o.stdout);
    assert!(began.elapsed() < Duration::from_secs(4), "{:?}", began.elapsed());
    let o = go(&w, "read", &["--json"]);
    assert_eq!(o.exit_code, 1);
    std::fs::remove_file(ctl(&w, "hang")).unwrap();

    // Deleting the socket leaves the server unreachable for the window's own cleanup: kill it by pid.
    struct KillServer(String);
    impl Drop for KillServer {
        fn drop(&mut self) {
            let _ = std::process::Command::new("/bin/kill").arg(&self.0).status();
        }
    }
    let _server = KillServer(w.query("#{pid}"));
    std::fs::remove_file(&w.socket).unwrap();
    let o = go(&w, "read", &["--json"]);
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (4, Value::from("stale_target")));
    assert!(!w.socket.exists(), "reading created the socket again");
}

#[test]
fn a_window_that_publishes_another_host_while_a_wait_runs_ends_the_wait_stale() {
    let w = start("echo WAITING");
    wait_on_screen(&w, "WAITING");
    let (dir, pid) = (w.state_dir.clone(), w.child_pid());
    let changer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(800));
        let mut b = binding::read(&dir, pid, SUP_START).unwrap();
        b.session = "another-session".into();
        binding::write(&dir, &b).unwrap();
    });
    let began = Instant::now();
    let o = go(&w, "wait-text", &["--json", "--timeout", "30", "--", "NEVER"]);
    changer.join().unwrap();
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (4, Value::from("stale_target")), "{}", o.stdout);
    assert!(began.elapsed() < Duration::from_secs(5));
}

#[test]
fn a_refused_address_and_a_bad_argument_never_reach_tmux() {
    let w = start("echo X");
    let refused = Resolution {
        supervisor_pid: 0,
        supervisor_start: String::new(),
        refusal: Some(tally_terminal_host::observe::Refusal { state: "not_found".into(), exit_code: 3, message: "no window".into() }),
    };
    let o = run("read", &args(&["--json"]), &w.state_dir, &w.hosts(), refused);
    assert_eq!((o.exit_code, doc(&o)["state"].clone()), (3, Value::from("not_found")));
    let o = go(&w, "read", &["--lines", "0"]);
    assert_eq!((o.exit_code, o.stdout.is_empty()), (2, true));
    assert!(log(&w).is_empty());
}

#[test]
fn a_repeated_or_malformed_target_is_a_usage_error_before_any_window_is_read() {
    let dir = std::env::temp_dir();
    let go = |verb: &str, argv: &[&str]| {
        let argv: Vec<String> = argv.iter().map(|s| s.to_string()).collect();
        let resolution = Resolution { supervisor_pid: 1, supervisor_start: "x".into(), refusal: None };
        run(verb, &argv, &dir, &dir, resolution)
    };
    for verb in ["read", "wait-text"] {
        let tail: &[&str] = if verb == "read" { &[] } else { &["--", "x"] };
        for twice in [["--target", "t1", "--target", "t2"], ["--target", "t1", "--target", "t1"]] {
            let argv: Vec<&str> = twice.iter().chain(["--json"].iter()).chain(tail).copied().collect();
            let o = go(verb, &argv);
            let v: Value = serde_json::from_str(&o.stdout).unwrap();
            assert_eq!((o.exit_code, v["state"].clone(), v["target"].clone()), (2, Value::from("usage"), Value::Null), "{verb} {argv:?}");
            assert!(v["reason"].as_str().unwrap().contains("--target"), "{v}");
        }
        for bad in ["t0", "t01", "t3w5e11264sgsg"] {
            let argv: Vec<&str> = ["--target", bad].iter().chain(tail).copied().collect();
            assert_eq!(go(verb, &argv).exit_code, 2, "{verb} {bad}");
        }
    }
}
