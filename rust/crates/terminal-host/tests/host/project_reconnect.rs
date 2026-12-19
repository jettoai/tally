//! Real isolated tmux client, local socket fixtures for Herdr. No user terminal is touched.
use super::*;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::thread;
use tally_terminal_host::desktop::{spaces::Route, Desktop};

fn server(home: &Path, path: &str) -> UnixListener {
    let path = home.join(path);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    UnixListener::bind(path).unwrap()
}

fn read(socket: &UnixStream) -> Value {
    let mut line = String::new();
    BufReader::new(socket).read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

fn core(listener: &UnixListener, terminals: Value) -> thread::JoinHandle<()> {
    let listener = listener.try_clone().unwrap();
    thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let mut messages = vec![
            ("hello", json!({"core":{"id":"test"},"generation":1})),
            ("terminal.list", json!({"terminals":terminals})),
        ];
        if let Some(t) = terminals.get(0) {
            messages.push(("terminal.get", t.clone()));
        }
        for (method, result) in messages {
            let msg = read(&socket);
            assert_eq!(msg["method"], method);
            let reply = json!({"id":msg["id"],"result":result,"jsonrpc":"2.0"});
            writeln!(socket, "{reply}").unwrap();
        }
    })
}

#[test]
fn new_project_then_new_tab_then_focus_the_live_client() {
    let w = Window::start("project", "exec sleep 600");
    assert!(w.publish(SUP_START));
    let binding = binding::read(&w.state_dir, w.child_pid(), SUP_START).unwrap();
    let project = w.home.join("test folder");
    std::fs::create_dir_all(&project).unwrap();
    let listener = server(&w.home, ".local/state/herdr-core/default/default.sock");
    let app = server(&w.home, ".config/herdr-app/herdr-app.sock");
    let desktop = Desktop {
        home: &w.home,
        pid: std::process::id(),
    };
    let route = |focus| {
        desktop
            .route(&w.state_dir, &binding, project.to_str(), |_, _| None, focus)
            .unwrap()
    };
    let helper = Path::new("/bin/echo");
    let shown = json!({"spaces":[{"machine":null,"folder":project,"name":"test folder","id":"s2","active":false,
                                   "tabs":[{"terminals":[{"terminal":"t9","pane":"p9"}]}]}]});
    let session = json!({"space":"s2","tab":"b1","terminal":"t9"});
    let server = thread::spawn(move || {
        let ls = json!({"ls":true});
        let argv = json!([helper, "attach", "t2n"]);
        for (expected, reply) in [
            (ls.clone(), json!({"spaces":[]})),
            (
                json!({"do":"space.new","args":{"name":"test folder","machine":"","folder":shown["spaces"][0]["folder"],"argv":argv,"focus":true}}),
                session.clone(),
            ),
            (ls.clone(), shown.clone()),
            (
                json!({"do":"tab.new","args":{"space":"s2","folder":shown["spaces"][0]["folder"],"argv":argv,"focus":true}}),
                session,
            ),
            (ls.clone(), shown.clone()),
            (ls.clone(), shown.clone()),
            (json!({"do":"pane.focus","args":{"pane":"p9"}}), json!({"ok":true})),
            (json!({"status":true}), json!({"focused_pane":"p9"})),
            (ls, shown),
        ] {
            let (mut socket, _) = app.accept().unwrap();
            assert_eq!(read(&socket), expected);
            writeln!(socket, "{reply}").unwrap();
        }
    });
    let first = core(&listener, json!([]));
    let Route::Choose(create) = route(false) else {
        panic!("expected space.new")
    };
    assert!(desktop.reconnect(&create, &create[0], helper, "t2n"));
    first.join().unwrap();
    let second = core(&listener, json!([]));
    let Route::Choose(tabs) = route(false) else {
        panic!("expected tab.new")
    };
    assert!(
        !desktop.reconnect(&tabs, &create[0], helper, "t2n"),
        "stale menu would duplicate the space"
    );
    assert!(desktop.reconnect(&tabs, &tabs[0], helper, "t2n"));
    second.join().unwrap();

    // Herdr creates a shell, which stays alive while the attached client runs.
    let mut argv = vec!["/bin/sh".into(), "-c".into(), r#""$@"; exit $?"#.into(), "shell".into()];
    argv.extend(exec_argv(plan_for(&w)));
    let _client = w.attach_client(&argv);
    let clients = tmux_cmd(&w.socket)
        .args(["list-clients", "-F", "#{client_pid}"])
        .output()
        .unwrap();
    let pid: u32 = String::from_utf8(clients.stdout).unwrap().trim().parse().unwrap();
    let shell = tally_terminal_host::proc_tty::bsd_info(pid).unwrap().pbi_ppid;
    assert_ne!(shell, pid);
    let third = core(&listener, json!([{"address":"t9","created_ms":1,"state":"live","pid":shell}]));
    assert!(matches!(route(true),Route::Pane(id) if id == "p9"));
    third.join().unwrap();
    server.join().unwrap();
}
