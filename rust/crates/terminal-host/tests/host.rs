//! A real tmux, a fake provider, and the closing and reopening of a terminal window.
mod common;
#[cfg(target_os = "macos")]
#[path = "host/project_reconnect.rs"]
mod project_reconnect;
use common::*;
use std::path::Path;
use std::process::Command;
use tally_terminal_host::attach::{self, Plan, Refusal};
use tally_terminal_host::binding::{self, Binding};
use tally_terminal_host::{launch, tmux};

const SUP_START: &str = "start-1";

fn plan_for(w: &Window) -> Plan {
    attach::plan(&w.state_dir, w.child_pid(), SUP_START, None)
}

fn exec_argv(plan: Plan) -> Vec<String> {
    match plan {
        Plan::Exec(argv) => argv,
        Plan::Refused(kind, why) => panic!("expected an attach, got {kind:?}: {why}"),
        Plan::HerdrCore => panic!("expected an attach, got a herdr core viewer"),
    }
}

fn refusal(plan: Plan) -> Refusal {
    match plan {
        Plan::Refused(kind, _) => kind,
        Plan::Exec(argv) => panic!("expected a refusal, got {argv:?}"),
        Plan::HerdrCore => panic!("expected a refusal, got a herdr core viewer"),
    }
}

#[test]
fn closing_the_terminal_keeps_the_provider_and_attach_returns_to_the_same_pane() {
    let w = Window::start("detach", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let (child, pane) = (w.child_pid(), w.pane_id.clone());

    let argv = exec_argv(plan_for(&w));
    let mut client = w.attach_client(&argv);
    assert_eq!(w.attached(), 1);

    // The window closes: the client goes away, nothing else may.
    w.detach_all();
    client.wait_exit();
    assert!(alive(child), "the provider died with the terminal");
    assert_eq!(w.query("#{pane_id}"), pane);
    assert_eq!(w.query("#{pane_pid}"), child.to_string());

    // `tally attach` again: still verified, and it lands on the same pane.
    let again = exec_argv(plan_for(&w));
    assert_eq!(again, argv);
    let _second = w.attach_client(&again);
    assert_eq!(w.attached(), 1);
    assert_eq!(w.query("#{pane_pid}"), child.to_string());
    assert!(alive(child));
}

#[test]
fn two_windows_in_one_directory_each_come_back_to_their_own() {
    let home = scratch("two");
    let a = Window::start_in(&home, "exec sleep 600");
    let b = Window::start_in(&home, "exec sleep 600");
    assert!(a.publish(SUP_START) && b.publish(SUP_START));
    let (ca, cb) = (a.child_pid(), b.child_pid());
    assert_ne!(ca, cb);
    let (pa, pb) = (exec_argv(plan_for(&a)), exec_argv(plan_for(&b)));
    assert!(pa.contains(&a.socket.to_string_lossy().into_owned()) && !pa.contains(&b.socket.to_string_lossy().into_owned()));
    assert!(pb.contains(&b.socket.to_string_lossy().into_owned()) && !pb.contains(&a.socket.to_string_lossy().into_owned()));
    let _ca = a.attach_client(&pa);
    let _cb = b.attach_client(&pb);
    assert_eq!(a.query("#{pane_pid}"), ca.to_string());
    assert_eq!(b.query("#{pane_pid}"), cb.to_string());
}

#[test]
fn a_window_that_lost_its_binding_never_attaches_to_a_neighbour() {
    let home = scratch("neighbour");
    let a = Window::start_in(&home, "exec sleep 600");
    let b = Window::start_in(&home, "exec sleep 600");
    assert!(a.publish(SUP_START) && b.publish(SUP_START));
    std::fs::remove_file(binding::path(&a.state_dir, a.child_pid())).unwrap();
    // B is alive and was published after A: the tempting "latest window" answer.
    assert_eq!(refusal(plan_for(&a)), Refusal::UnsupportedHost);
    // A binding left by an earlier process under the same pid is the same as none.
    assert_eq!(refusal(attach::plan(&b.state_dir, b.child_pid(), "another-start", None)), Refusal::UnsupportedHost);
}

#[test]
fn a_dead_server_is_stale_not_unsupported() {
    let w = Window::start("killed", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let child = w.child_pid();
    w.kill_server();
    wait_for("the provider to be killed with its server", || !alive(child));
    assert_eq!(refusal(plan_for(&w)), Refusal::StaleTarget);
}

#[test]
fn a_new_server_with_the_same_names_is_stale() {
    let w = Window::start("rebuilt", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let old: Binding = binding::read(&w.state_dir, w.child_pid(), SUP_START).unwrap();
    w.kill_server();
    wait_for("the old server to go", || tmux::probe(&w.socket, &old.pane_id).is_err());
    // The same socket path, the same session name, a fresh server and pane.
    let status = tmux_cmd(&w.socket)
        .args(["-f", "/dev/null", "new-session", "-d", "-s", &old.session, "-c", "/", "--", "/bin/sleep", "600"])
        .status()
        .unwrap();
    assert!(status.success());
    assert_eq!(refusal(plan_for(&w)), Refusal::StaleTarget);
}

#[test]
fn a_binding_with_the_wrong_server_start_time_is_stale() {
    // Everything else true: the live server, session, pane and pane process all match. Only the
    // recorded start time says this is another incarnation of the server.
    let w = Window::start("start-time", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let mut b = binding::read(&w.state_dir, w.child_pid(), SUP_START).unwrap();
    assert_eq!(refusal_or_ok(plan_for(&w)), None);
    b.server_start = format!("{}0", b.server_start);
    binding::write(&w.state_dir, &b).unwrap();
    assert_eq!(refusal(plan_for(&w)), Refusal::StaleTarget);
}

fn refusal_or_ok(plan: Plan) -> Option<Refusal> {
    match plan {
        Plan::Refused(kind, _) => Some(kind),
        Plan::Exec(_) | Plan::HerdrCore => None,
    }
}

#[test]
fn a_provider_that_ends_ends_the_window() {
    let w = Window::start("ends", "sleep 1");
    assert!(w.publish(SUP_START));
    let child = w.child_pid();
    wait_for("the provider to exit", || !alive(child));
    wait_for("the server to wind down", || tmux::probe(&w.socket, &w.pane_id).is_err());
    assert_eq!(refusal(plan_for(&w)), Refusal::StaleTarget);
}

#[test]
fn an_ordinary_terminal_window_has_nothing_to_attach_to() {
    let home = scratch("tty");
    assert_eq!(refusal(attach::plan(&home, 1234, SUP_START, None)), Refusal::UnsupportedHost);
}

#[test]
fn inside_the_same_server_attach_switches_the_client_and_inside_another_it_says_so() {
    let w = Window::start("inside", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let here = format!("{},{},0", w.socket.display(), w.query("#{pid}"));
    let argv = exec_argv(attach::plan(&w.state_dir, w.child_pid(), SUP_START, Some(&here)));
    assert!(argv.iter().any(|a| a.starts_with("switch-client -t ")) && !argv.iter().any(|a| a.starts_with("attach-session")));
    assert_eq!(argv[1], "-u", "switch-client carries the same global flag, which tmux accepts there");

    let other = scratch("inside-other");
    let theirs = format!("{},1,0", other.join("theirs.sock").display());
    std::fs::write(other.join("theirs.sock"), b"").unwrap();
    match attach::plan(&w.state_dir, w.child_pid(), SUP_START, Some(&theirs)) {
        Plan::Refused(Refusal::UnsupportedHost, why) => assert!(why.contains("tally attach") && !why.contains("attach-session") && !why.contains(&w.socket.to_string_lossy().into_owned()), "{why}"),
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_pane_in_the_users_own_tmux_is_bound_as_the_users_own_and_only_from_its_own_terminal() {
    let home = scratch("own");
    let hosts = launch::hosts_dir(&home);
    std::fs::create_dir_all(&hosts).unwrap();
    let own = home.join("own.sock");
    let ok = tmux_cmd(&own).args(["-f", "/dev/null", "new-session", "-d", "-s", "mine", "--", "/bin/sleep", "600"]).status().unwrap();
    assert!(ok.success());
    let probe_out = tmux_cmd(&own).args(["display-message", "-p", "#{pid} #{pane_id}"]).output().unwrap();
    let text = String::from_utf8(probe_out.stdout).unwrap();
    let (pid, pane) = text.trim().split_once(' ').unwrap();
    let env = format!("{},{pid},0", own.display());
    let tty_out = tmux_cmd(&own).args(["display-message", "-p", "#{pane_tty}"]).output().unwrap();
    let tty = String::from_utf8(tty_out.stdout).unwrap().trim().to_string();
    let captured = tmux::capture(&env, pane, &hosts, 4242, SUP_START, &tty);
    let elsewhere = tmux::capture(&env, pane, &hosts, 4242, SUP_START, "/dev/ttys999");
    assert!(own.starts_with(&home));
    let _ = tmux_cmd(&own).arg("kill-server").output();
    assert_eq!(captured.map(|b| (b.host, b.pane_tty)), Some((tally_terminal_host::host::HostKind::UserTmux, Some(tty))));
    assert_eq!(elsewhere, None);
}

#[test]
fn the_launch_command_runs_this_binary_in_one_private_server() {
    let home = scratch("plan");
    let hosts = launch::hosts_dir(&home);
    let args: Vec<String> = ["claude", "--model", "opus", "a;b", "c;", ";", "two words"].map(String::from).to_vec();
    let l = launch::plan(Path::new("/opt/homebrew/bin/tmux"), &hosts, "/x/tally", "/work dir", &args).unwrap();
    assert_eq!(std::fs::metadata(&hosts).unwrap().permissions().mode() & 0o777, 0o700);
    assert!(l.socket.starts_with(&hosts) && l.socket.to_string_lossy().len() < 100);
    let tail = &l.argv[l.argv.iter().position(|a| a == "--").unwrap() + 1..];
    assert_eq!(tail[0], "/x/tally");
    assert_eq!(&tail[1..], &args[..], "the pane's argv is passed through verbatim");
    assert!(!l.argv.iter().any(|a| a == "-d"));
    let at = |flag: &str| l.argv[l.argv.iter().position(|a| a == flag).unwrap() + 1].clone();
    assert_eq!(at("-S"), l.socket.to_string_lossy());
    assert_eq!(at("-c"), "/work dir");
    assert_eq!(at("-s"), l.session);
    let conf = std::fs::read_to_string(at("-f")).unwrap();
    assert!(conf.contains("status off") && conf.contains("escape-time 0") && !conf.contains("destroy-unattached"));
    let again = launch::plan(Path::new("/opt/homebrew/bin/tmux"), &hosts, "/x/tally", "/work dir", &args).unwrap();
    assert_ne!(again.socket, l.socket);
    assert_ne!(again.session, l.session);
}

use std::os::unix::fs::PermissionsExt;

#[test]
fn a_detached_launch_is_the_interactive_one_plus_detach_and_a_size() {
    let hosts = launch::hosts_dir(&scratch("detached"));
    let args: Vec<String> = ["claude", "--new"].map(String::from).to_vec();
    let tmux = Path::new("/opt/homebrew/bin/tmux");
    let d = launch::plan_detached(tmux, &hosts, "/x/tally", "/work dir", &args).unwrap();
    let at = |flag: &str| d.argv[d.argv.iter().position(|a| a == flag).unwrap() + 1].clone();
    assert_eq!((at("-x"), at("-y")), ("120".into(), "40".into()));
    let new_session = d.argv.iter().position(|a| a == "new-session").unwrap();
    assert_eq!(d.argv[new_session + 1], "-d");
    // Without the three extra flags, the same plan is the interactive command line.
    let before_command = |argv: &[String]| argv[..argv.iter().position(|a| a == "--").unwrap()].to_vec();
    let d_head = before_command(&d.argv);
    let without: Vec<&String> = d_head.iter().filter(|a| !["-d", "-x", "-y", "120", "40"].contains(&a.as_str())).collect();
    let i = launch::plan(tmux, &hosts, "/x/tally", "/work dir", &args).unwrap();
    let shape = |v: &[&String]| v.iter().enumerate().filter(|(_, a)| !a.contains("/.tally/hosts/") && !a.starts_with("tally-")).map(|(n, a)| (n, a.to_string())).collect::<Vec<_>>();
    assert_eq!(shape(&without), shape(&before_command(&i.argv).iter().collect::<Vec<_>>()));
}

#[test]
fn only_the_binding_that_names_the_launch_socket_is_found() {
    let state = scratch("bysocket");
    let mk = |pid: u32, socket: &str| Binding {
        version: binding::VERSION, supervisor_pid: pid, supervisor_start: format!("s{pid}"), socket: socket.into(), server_pid: 1, server_start: "1".into(),
        session: "tally-a".into(), pane_id: "%0".into(), pane_pid: 2, host: Default::default(), pane_tty: None,
    };
    binding::write(&state, &mk(10, "/h/a.sock")).unwrap();
    binding::write(&state, &mk(11, "/h/b.sock")).unwrap();
    assert_eq!(binding::find_by_socket(&state, "/h/a.sock").map(|b| b.supervisor_pid), Some(10));
    assert_eq!(binding::find_by_socket(&state, "/h/b.sock").map(|b| b.supervisor_pid), Some(11));
    assert_eq!(binding::find_by_socket(&state, "/h/c.sock"), None, "the newest binding is not the answer for a socket nobody published");
}

/// SIGCONT on drop, so a failed assertion cannot leave a stopped server for `kill-server` to hang on.
struct Resume(i32);

impl Drop for Resume {
    fn drop(&mut self) {
        // SAFETY: signalling the tmux server this test started.
        unsafe { libc::kill(self.0, libc::SIGCONT) };
    }
}

#[test]
fn a_server_is_up_gone_or_unknown_by_connecting_to_its_socket() {
    let w = Window::start("alive", "exec sleep 600");
    assert_eq!(tmux::alive(&w.socket), Some(true));
    let pid: i32 = w.query("#{pid}").parse().unwrap();

    // Stopped, not dead: it still takes the connection, so it is not gone.
    let resume = Resume(pid);
    // SAFETY: signalling the tmux server this test started.
    unsafe { libc::kill(pid, libc::SIGSTOP) };
    for _ in 0..20 {
        assert_eq!(tmux::alive(&w.socket), Some(true), "a stopped server was judged gone");
    }
    drop(resume);
    assert!(tmux::probe(&w.socket, &w.pane_id).is_ok(), "the server did not come back after repeated connects");

    // Dead with its socket file left behind (SIGKILL, as a crash does).
    // SAFETY: as above.
    unsafe { libc::kill(pid, libc::SIGKILL) };
    wait_for("the server to die", || !alive(pid as u32));
    assert!(w.socket.exists(), "the stale socket file is the case under test");
    assert_eq!(tmux::alive(&w.socket), Some(false));
    std::fs::remove_file(&w.socket).unwrap();
    assert_eq!(tmux::alive(&w.socket), Some(false), "no socket file");

    // Not told: a socket in a folder this process may not enter.
    let locked = scratch("locked");
    std::fs::write(locked.join("x.sock"), "").unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();
    let said = tmux::alive(&locked.join("x.sock"));
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(said, None);
}

#[test]
fn a_folder_name_with_a_hash_is_where_the_window_really_opens() {
    let home = scratch("hash");
    let hosts = launch::hosts_dir(&home);
    let names = ["C#Sharp", "my#hash", "a##b", "C#", "repo#42", "plain name"];
    let mut got = Vec::new();
    for (i, name) in names.iter().enumerate() {
        let dir = home.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        let out = home.join(format!("pwd-{i}"));
        let inner = ["-c".to_string(), format!("pwd -P > '{}'; exec sleep 60", out.display())];
        let l = launch::plan_detached_under(Some("/bin/sh"), &tmux_bin(), &hosts, "/bin/sh", dir.to_str().unwrap(), &inner).unwrap();
        assert!(Command::new(&l.argv[0]).args(&l.argv[1..]).env_remove("TMUX").status().unwrap().success(), "{:?}", l.argv);
        wait_for("the pane to report its folder", || std::fs::read_to_string(&out).is_ok_and(|s| !s.trim().is_empty()));
        assert!(l.socket.starts_with(&home));
        let _ = tmux_cmd(&l.socket).arg("kill-server").output();
        got.push((name.to_string(), std::fs::read_to_string(&out).unwrap().trim().to_string()));
    }
    let want: Vec<_> = names.iter().map(|n| (n.to_string(), home.join(n).display().to_string())).collect();
    assert_eq!(got, want);
}
