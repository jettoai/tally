//! The pure comparison of a binding against what the server says: one test per field, so a check
//! that stops reading one of them turns exactly one test red.
use tally_terminal_host::binding::{verify, Binding, Live, Verdict, VERSION};
use tally_terminal_host::host::HostKind;

fn binding() -> Binding {
    Binding {
        version: VERSION,
        supervisor_pid: 4242,
        supervisor_start: "100".into(),
        socket: "/h/a.sock".into(),
        server_pid: 900,
        server_start: "1700000000".into(),
        session: "tally-aa".into(),
        pane_id: "%0".into(),
        pane_pid: 4242,
        host: HostKind::TallyTmux,
        pane_tty: Some("/dev/ttys004".into()),
    }
}

fn live() -> Live {
    Live {
        server_pid: 900,
        server_start: "1700000000".into(),
        session_name: "tally-aa".into(),
        session_id: "$3".into(),
        pane_id: "%0".into(),
        pane_pid: 4242,
        pane_dead: false,
        pane_tty: "/dev/ttys004".into(),
        attached: 1,
    }
}

fn stale(l: Live) -> bool {
    matches!(verify(&binding(), &l), Verdict::Stale(_))
}

#[test]
fn the_same_pane_matches_and_names_the_session_to_attach_by() {
    assert_eq!(verify(&binding(), &live()), Verdict::Match { session_id: "$3".into() });
}

#[test]
fn a_different_server_pid_is_stale() {
    assert!(stale(Live { server_pid: 901, ..live() }));
}

#[test]
fn a_different_server_start_time_is_stale_even_when_everything_else_matches() {
    // pid reuse: a new server that got the dead one's pid, same socket path, same names.
    assert!(stale(Live { server_start: "1700000999".into(), ..live() }));
}

#[test]
fn a_replaced_session_name_is_stale() {
    assert!(stale(Live { session_name: "tally-bb".into(), ..live() }));
}

#[test]
fn a_different_pane_id_or_pane_process_is_stale() {
    assert!(stale(Live { pane_id: "%1".into(), ..live() }));
    assert!(stale(Live { pane_pid: 4243, ..live() }));
}

#[test]
fn an_ended_pane_is_stale() {
    assert!(stale(Live { pane_dead: true, ..live() }));
}

#[test]
fn a_detached_window_is_not_an_ended_one() {
    // Closing the terminal leaves zero clients; that is the whole point of the window.
    assert_eq!(verify(&binding(), &Live { attached: 0, ..live() }), Verdict::Match { session_id: "$3".into() });
}

#[test]
fn a_pane_on_another_terminal_is_stale() {
    assert!(stale(Live { pane_tty: "/dev/ttys005".into(), ..live() }));
}

#[test]
fn a_binding_from_before_the_terminal_was_recorded_still_matches() {
    let old = Binding { pane_tty: None, ..binding() };
    assert_eq!(verify(&old, &Live { pane_tty: "/dev/ttys099".into(), ..live() }), Verdict::Match { session_id: "$3".into() });
}

#[test]
fn only_a_tally_owned_server_is_held_to_its_session_name() {
    let renamed = Live { session_name: "mine".into(), ..live() };
    assert!(matches!(verify(&binding(), &renamed), Verdict::Stale(_)));
    let users = Binding { host: HostKind::UserTmux, ..binding() };
    assert_eq!(verify(&users, &renamed), Verdict::Match { session_id: "$3".into() });
}
