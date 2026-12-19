//! A window started inside the user's own tmux (and one inside herdr): recorded by the supervisor,
//! reconnected to the exact pane, and refused with the reason when it cannot be. Every server here
//! is an isolated socket under a scratch directory.
mod common;
use common::*;
use tally_terminal_host::attach::{self, Plan, Refusal};
use tally_terminal_host::host::{self, HostEnv, HostKind};
use tally_terminal_host::{binding, launch};

const START: &str = "start-1";

fn argv_of(plan: Plan) -> Vec<String> {
    match plan {
        Plan::Exec(argv) => argv,
        Plan::Refused(kind, why) => panic!("expected an attach, got {kind:?}: {why}"),
        Plan::HerdrCore => panic!("expected an attach, got a herdr core viewer"),
    }
}

fn server_gone(u: &User) -> bool {
    !tmux_cmd(&u.socket).arg("has-session").status().unwrap().success()
}

fn refused(plan: Plan) -> (Refusal, String) {
    match plan {
        Plan::Refused(kind, why) => (kind, why),
        Plan::Exec(argv) => panic!("expected a refusal, got {argv:?}"),
        Plan::HerdrCore => panic!("expected a refusal, got a herdr core viewer"),
    }
}

#[test]
fn a_window_in_the_users_own_tmux_comes_back_to_its_own_pane() {
    let u = User::start();
    let (a, _b) = (u.new_window("a"), u.new_window("b"));
    let (sup, kind) = u.publish(&a, START);
    assert_eq!(kind, HostKind::UserTmux);
    assert_eq!(binding::read(&u.state_dir, sup, START).unwrap().pane_id, a);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    assert!(argv.windows(2).any(|w| w[0] == "-t" && w[1] == a), "{argv:?}");
    assert!(argv.contains(&format!("attach-session -t {a}")), "{argv:?}");
    assert_eq!(argv[1], "-u", "a client with no UTF-8 locale (an ssh without LANG) must still draw wide characters: {argv:?}");
    let (_client, pane) = u.attach_new_client(&argv);
    assert_eq!(pane, a);
    assert_eq!(u.field(&a, "#{pane_pid}"), sup.to_string());
    let d = host::describe(&u.state_dir, sup, START);
    assert_eq!((d.host, d.attach, d.read_screen, d.native_state, d.screen_state), (HostKind::UserTmux, true, false, false, false));
}

#[test]
fn two_panes_with_the_same_title_and_name_attach_only_by_pane_id() {
    let u = User::start();
    let (a, b) = (u.new_window("claude"), u.new_window("claude"));
    for p in [&a, &b] {
        u.tmux(&["select-pane", "-t", p, "-T", "claude"]);
    }
    let (sup, _) = u.publish(&a, START);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    assert!(!argv.iter().any(|x| x.contains("claude") || x.contains("work") || x.contains(&b)), "{argv:?}");
    let (_client, pane) = u.attach_new_client(&argv);
    assert_eq!(pane, a);
    assert_ne!(pane, b);
}

#[test]
fn a_restarted_server_reusing_pane_ids_is_stale() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    assert!(matches!(attach::plan(&u.state_dir, sup, START, None), Plan::Exec(_)));
    u.kill_server();
    wait_for("the server to go", || server_gone(&u));
    u.boot();
    assert_eq!(u.new_window("a"), a, "the new server must reuse the pane id for this test to mean anything");
    let (kind, why) = refused(attach::plan(&u.state_dir, sup, START, None));
    assert_eq!(kind, Refusal::StaleTarget, "{why}");
    assert!(u.clients().is_empty());
}

#[test]
fn the_guard_refuses_a_server_swapped_between_check_and_attach() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    u.kill_server();
    wait_for("the server to go", || server_gone(&u));
    u.boot();
    assert_eq!(u.new_window("a"), a);
    let (rc, out) = run_in_pty(&argv);
    assert_ne!(rc, 0, "{out}");
    assert!(out.contains("stale_target"), "{out}");
    assert!(u.clients().is_empty());
}

#[test]
fn every_clause_of_the_guard_refuses_on_its_own() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    let b = binding::read(&u.state_dir, sup, START).unwrap();
    let cond = argv[8].clone();
    let clauses = [
        format!("#{{pid}},{}}}", b.server_pid),
        "#{pane_dead},0}".to_string(),
        format!("#{{start_time}},{}}}", b.server_start),
        format!("#{{pane_pid}},{}}}", b.pane_pid),
        format!("#{{pane_tty}},{}}}", b.pane_tty.clone().unwrap()),
    ];
    for clause in clauses {
        assert!(cond.contains(&clause), "the guard has no `{clause}`: {cond}");
        // Same server, same pane, one expected value wrong: tmux itself must refuse.
        let mut wrong = argv.clone();
        wrong[8] = cond.replace(&clause, &clause.replacen(',', ",x", 1));
        let (rc, out) = run_in_pty(&wrong);
        assert_ne!(rc, 0, "{clause}: {out}");
        assert!(out.contains("stale_target"), "{clause}: {out}");
        assert!(u.clients().is_empty(), "{clause}");
    }
    // The untampered guard attaches, so a refusal above came from the one wrong value.
    let (_client, pane) = u.attach_new_client(&argv);
    assert_eq!(pane, a);
}

#[test]
fn a_refusal_never_touches_a_session_that_has_the_old_placeholder_name() {
    let u = User::start();
    let a = u.new_window("a");
    // The name the refusal used to delete; a user's own session could carry it.
    u.tmux(&["new-session", "-d", "-s", "__tally_no_such_session__"]);
    let (sup, _) = u.publish(&a, START);
    let mut argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    argv[8] = argv[8].replacen("#{pane_pid},", "#{pane_pid},x", 1);
    let (rc, out) = run_in_pty(&argv);
    assert_ne!(rc, 0, "{out}");
    assert!(out.contains("stale_target"), "{out}");
    let sessions = u.tmux(&["list-sessions", "-F", "#{session_name}"]);
    assert!(sessions.lines().any(|s| s == "__tally_no_such_session__"), "the refusal deleted a session: {sessions}");
    assert!(u.clients().is_empty());
}

#[test]
fn inside_another_tmux_server_the_hint_is_tally_attach_not_a_bare_tmux_command() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    let other = format!("{}/other.sock,1,0", u.home.display());
    let (kind, why) = refused(attach::plan(&u.state_dir, sup, START, Some(&other)));
    assert_eq!(kind, Refusal::UnsupportedHost);
    assert!(why.contains("tally attach"), "{why}");
    assert!(!why.contains("attach-session") && !why.contains("-S "), "{why}");
}

#[test]
fn moving_focus_is_not_attaching() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    let observer = vec![argv[0].clone(), "-S".into(), argv[3].clone(), "attach-session".into(), "-t".into(), "work:0".into()];
    let (_obs, shown) = u.attach_new_client(&observer);
    assert_ne!(shown, a);
    // The control: the same command with a focus change instead of an attach adds no client.
    let focus: Vec<String> = argv.iter().map(|x| x.replace("attach-session", "select-pane")).collect();
    assert!(focus.iter().any(|x| x.starts_with("select-pane")));
    let (rc, out) = run_in_pty(&focus);
    assert_eq!(u.clients().len(), 1, "a focus change must not count as a client (rc {rc}: {out})");
    // The real thing adds a client that shows A.
    let (_client, pane) = u.attach_new_client(&argv);
    assert_eq!(pane, a);
}

#[test]
fn renaming_moving_and_reindexing_the_users_tmux_keeps_the_window() {
    let u = User::start();
    let (a, b) = (u.new_window("a"), u.new_window("b"));
    u.tmux(&["new-session", "-d", "-s", "other"]);
    let (sup, _) = u.publish(&a, START);
    let steps: [(&str, Vec<&str>); 4] = [
        ("rename-session", vec!["rename-session", "-t", "work", "mine"]),
        ("move-window", vec!["move-window", "-d", "-s", &a, "-t", "mine:9"]),
        ("swap-pane", vec!["swap-pane", "-s", &a, "-t", &b]),
        ("break-pane", vec!["break-pane", "-d", "-s", &a, "-t", "other:"]),
    ];
    for (name, step) in steps {
        u.tmux(&step);
        let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
        let (client, pane) = u.attach_new_client(&argv);
        assert_eq!(pane, a, "after {name}");
        drop(client);
        wait_for("the client to go", || u.clients().is_empty());
    }
}

#[test]
fn a_stale_tmux_environment_is_unknown_not_bound() {
    let u = User::start();
    let a = u.new_window("a");
    let pid: u32 = u.field(&a, "#{pane_pid}").parse().unwrap();
    let hosts = launch::hosts_dir(&u.home);
    // An environment inherited from a tmux that is gone.
    let gone = HostEnv {
        tmux: Some(format!("{}/gone.sock,1,0", u.home.display())),
        tmux_pane: Some("%0".into()),
        supervisor_tty: Some("/dev/ttys999".into()),
        ..HostEnv::default()
    };
    assert_eq!(host::publish(&u.state_dir, &hosts, pid, START, &gone), HostKind::Unknown);
    // A live pane that is not the one this process runs in.
    let elsewhere = HostEnv { supervisor_tty: Some("/dev/ttys999".into()), ..u.env_of(&a) };
    assert_eq!(host::publish(&u.state_dir, &hosts, pid, START, &elsewhere), HostKind::Unknown);
    assert!(binding::read(&u.state_dir, pid, START).is_none());
    assert_eq!(host::describe(&u.state_dir, pid, START).host, HostKind::Unknown);
    let (kind, why) = refused(attach::plan(&u.state_dir, pid, START, None));
    assert_eq!(kind, Refusal::UnsupportedHost);
    assert!(why.contains("could not be identified"), "{why}");
    // An unknown host is tried again, and a correct environment then binds.
    assert_eq!(host::publish(&u.state_dir, &hosts, pid, START, &u.env_of(&a)), HostKind::UserTmux);
    assert!(binding::read(&u.state_dir, pid, START).is_some());
}

#[test]
fn nested_hosts_follow_the_supervisors_own_terminal() {
    let u = User::start();
    let a = u.new_window("a");
    let pid: u32 = u.field(&a, "#{pane_pid}").parse().unwrap();
    let hosts = launch::hosts_dir(&u.home);
    let herdr = |env: HostEnv| HostEnv {
        hc_terminal_id: Some("t5".into()),
        hc_terminal_socket: Some("/x/core.sock".into()),
        ..env
    };
    // Both environments are set and the pane's terminal is the supervisor's: tmux is the innermost.
    assert_eq!(host::publish(&u.state_dir, &hosts, pid, START, &herdr(u.env_of(&a))), HostKind::UserTmux);
    // The tmux environment is stale (another terminal): herdr is what is left.
    let stale = herdr(HostEnv { supervisor_tty: Some("/dev/ttys999".into()), ..u.env_of(&a) });
    assert_eq!(host::publish(&u.state_dir, &hosts, pid + 1, START, &stale), HostKind::HerdrCore);
}

#[test]
fn herdr_windows_list_their_native_identity_and_attach_nowhere() {
    let state = scratch("herdr").join("state");
    let hosts = state.join("hosts");
    let core = HostEnv {
        hc_terminal_id: Some("t5".into()),
        hc_terminal_socket: Some("/x/core.sock".into()),
        supervisor_tty: Some("/dev/ttys004".into()),
        ..HostEnv::default()
    };
    let tui = HostEnv {
        herdr_env: Some("1".into()),
        herdr_socket_path: Some("/x/herdr.sock".into()),
        herdr_pane_id: Some("w1:p2".into()),
        herdr_workspace_id: Some("w1".into()),
        supervisor_tty: Some("/dev/ttys005".into()),
        ..HostEnv::default()
    };
    assert_eq!(host::publish(&state, &hosts, 701, START, &core), HostKind::HerdrCore);
    assert_eq!(host::publish(&state, &hosts, 702, START, &tui), HostKind::HerdrTui);
    let (kind, why) = refused(attach::plan(&state, 701, START, None));
    assert_eq!(kind, Refusal::UnsupportedHost);
    assert!(why.contains("t5") && why.contains("/x/core.sock") && why.contains("hc attach t5"), "{why}");
    let (kind, why) = refused(attach::plan(&state, 702, START, None));
    assert_eq!(kind, Refusal::UnsupportedHost);
    assert!(why.contains("w1:p2"), "{why}");
    for pid in [701, 702] {
        let d = host::describe(&state, pid, START);
        assert_eq!((d.attach, d.read_screen, d.native_state, d.screen_state), (false, false, false, false));
    }
    assert_eq!(host::describe(&state, 701, START).host.name(), "herdr_core");
    assert_eq!(host::describe(&state, 702, START).host.name(), "herdr_tui");
    // Nothing that reads or reconnects a herdr window may start `hc` or `herdr`.
    for source in [include_str!("../src/host.rs"), include_str!("../src/attach.rs")] {
        assert!(!source.contains("Command::new"));
    }
}

#[test]
fn an_ordinary_terminal_is_tty_and_leaves_nothing_behind() {
    let state = scratch("plain").join("state");
    let plain = HostEnv { supervisor_tty: Some("/dev/ttys004".into()), ..HostEnv::default() };
    assert_eq!(host::publish(&state, &state.join("hosts"), 703, START, &plain), HostKind::Tty);
    assert_eq!(host::describe(&state, 703, START).host, HostKind::Tty);
    assert!(!state.exists() || std::fs::read_dir(&state).unwrap().next().is_none());
}

#[test]
fn an_old_v1_binding_still_reads_as_a_private_window() {
    let state = scratch("old").join("state");
    std::fs::create_dir_all(&state).unwrap();
    let old = r#"{"version":1,"supervisorPid":9001,"supervisorStart":"start-1","socket":"/h/a.sock","serverPid":900,"serverStart":"1700000000","session":"tally-aa","paneId":"%0","panePid":9001}"#;
    std::fs::write(binding::path(&state, 9001), old).unwrap();
    let b = binding::read(&state, 9001, START).unwrap();
    assert_eq!((b.host, b.pane_tty), (HostKind::TallyTmux, None));
}

#[test]
fn attach_never_starts_a_tmux_server() {
    let u = User::start();
    let a = u.new_window("a");
    let (sup, _) = u.publish(&a, START);
    let argv = argv_of(attach::plan(&u.state_dir, sup, START, None));
    u.kill_server();
    wait_for("the server to go", || server_gone(&u));
    // tmux leaves the socket file behind; without it, a command that starts a server would show.
    let _ = std::fs::remove_file(&u.socket);
    let (rc, _) = run_in_pty(&argv);
    assert_ne!(rc, 0);
    assert!(!u.socket.exists(), "the guarded attach started a server");
    assert_eq!(refused(attach::plan(&u.state_dir, sup, START, None)).0, Refusal::StaleTarget);
}
