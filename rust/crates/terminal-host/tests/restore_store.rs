//! Two herdr Core panes in one directory (the 2026-12-12 voice reboot): each keeps its own
//! conversation across a boot, whichever pane asks first. Sidecars and `.launch` files are written
//! by hand; no tmux, no herdr, no process is started.
mod common;
use common::scratch;
use std::path::{Path, PathBuf};
use tally_terminal_host::host::{native_path, HostKind, Native};
use tally_terminal_host::restore_store::{self as rs, Lookup, Window};

const VOICE: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";

struct World {
    root: PathBuf,
    state: PathBuf,
    restore: PathBuf,
    cwd: String,
}

fn world() -> World {
    let root = scratch("restore");
    let (state, restore) = (root.join("state"), root.join("restore"));
    let cwd = root.join("voice");
    std::fs::create_dir_all(&state).unwrap();
    std::fs::create_dir_all(&cwd).unwrap();
    World { cwd: cwd.to_str().unwrap().into(), root, state, restore }
}

/// A supervisor `pid` whose Core terminal `address` (created at `created`) was bound to it.
fn supervisor(w: &World, pid: u32, address: &str, created: u64, kind: HostKind) {
    let n = Native {
        version: 1,
        supervisor_pid: pid,
        supervisor_start: format!("start{pid}"),
        kind,
        socket: Some("/tmp/core.sock".into()),
        terminal: Some(address.into()),
        workspace: None,
        core_id: Some("core-1".into()),
        terminal_pid: Some(pid + 1),
        created_ms: Some(created),
        tty: Some("/dev/ttys009".into()),
    };
    std::fs::write(native_path(&w.state, pid), serde_json::to_vec(&n).unwrap()).unwrap();
    let launch = format!(r#"{{"cwd":"{}","args":["--model","opus","--settings","{{\"token\":\"SECRET\"}}"]}}"#, w.cwd);
    std::fs::write(w.state.join(format!("{pid}.launch")), launch).unwrap();
}

fn record(w: &World, pid: u32, conversation: &str, boot: &str) -> bool {
    let start = format!("start{pid}");
    let win = Window { provider: "claude", conversation, account: "acct", supervisor_pid: pid, supervisor_start: &start };
    rs::record(&w.restore, &w.state, &win, boot).unwrap()
}

fn pane(address: &str, created: u64) -> String {
    format!("core.core-1.{address}.{created}")
}

fn ask(w: &World, address: &str, created: u64) -> Lookup {
    rs::lookup(&w.restore, &pane(address, created), &w.cwd)
}

fn found(l: Lookup) -> rs::Entry {
    match l {
        Lookup::Found(e) => e,
        other => panic!("expected a record, got {other:?}"),
    }
}

/// Step 1 and the reordered half of step 3: two panes, one directory, each asked in either order.
#[test]
fn two_panes_in_one_directory_each_get_their_own_full_conversation() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrCore);
    supervisor(&w, 102, "t20", 2000, HostKind::HerdrCore);
    assert!(record(&w, 101, VOICE, "boot1"));
    assert!(record(&w, 102, OTHER, "boot1"));
    for order in [[("t1z", 1000, VOICE), ("t20", 2000, OTHER)], [("t20", 2000, OTHER), ("t1z", 1000, VOICE)]] {
        for (address, created, want) in order {
            let e = found(ask(&w, address, created));
            assert_eq!((e.conversation.as_str(), e.cwd.as_str()), (want, std::fs::canonicalize(&w.cwd).unwrap().to_str().unwrap()));
        }
    }
    assert_eq!(found(ask(&w, "t1z", 1000)).args, ["--model", "opus"], "only the allow-listed axes are kept, never the settings JSON");
    assert!(!std::fs::read_to_string(w.restore.join(format!("{}.json", pane("t1z", 1000)))).unwrap().contains("SECRET"));
}

/// Step 3's late pane: after a reboot t1z resumes first and records under the new boot; t20, which
/// comes late, still gets the mapping the previous boot left.
#[test]
fn a_pane_that_comes_late_still_gets_the_previous_boot_mapping() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrCore);
    supervisor(&w, 102, "t20", 2000, HostKind::HerdrCore);
    assert!(record(&w, 101, VOICE, "boot1"));
    assert!(record(&w, 102, OTHER, "boot1"));
    // New boot: pids and ttys are new, the core id, the addresses and the creation times are kept.
    supervisor(&w, 301, "t1z", 1000, HostKind::HerdrCore);
    assert!(record(&w, 301, VOICE, "boot2"), "the boot is part of what is recorded");
    let late = found(ask(&w, "t20", 2000));
    assert_eq!((late.conversation.as_str(), late.boot.as_str()), (OTHER, "boot1"));
}

#[test]
fn only_a_change_writes_and_a_clear_moves_the_pane_to_its_new_conversation() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrCore);
    assert!(record(&w, 101, VOICE, "boot1"));
    assert!(!record(&w, 101, VOICE, "boot1"), "an idle window costs no write");
    assert!(record(&w, 101, OTHER, "boot1"));
    assert_eq!(found(ask(&w, "t1z", 1000)).conversation, OTHER);
}

#[test]
fn a_window_that_ends_on_its_own_leaves_nothing_but_only_its_own_supervisor_may_say_so() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrCore);
    supervisor(&w, 301, "t1z", 1000, HostKind::HerdrCore);
    assert!(record(&w, 301, VOICE, "boot2"));
    rs::retire(&w.restore, &w.state, 101, "start101");
    assert_eq!(found(ask(&w, "t1z", 1000)).conversation, VOICE, "the older supervisor of that pane cannot retire the newer one's record");
    rs::retire(&w.restore, &w.state, 301, "start301");
    assert_eq!(ask(&w, "t1z", 1000), Lookup::Missing);
}

#[test]
fn nothing_is_recorded_for_a_pane_that_is_not_shown_to_be_the_supervisors_or_a_name_that_is_not_plain() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrTui);
    assert!(!record(&w, 101, VOICE, "boot1"), "a herdr TUI pane has no key that survives a reboot");
    supervisor(&w, 102, "t20", 2000, HostKind::HerdrCore);
    assert!(!record(&w, 102, "../../escape", "boot1"));
    let mut n: Native = serde_json::from_slice(&std::fs::read(native_path(&w.state, 102)).unwrap()).unwrap();
    n.core_id = None; // reachable but not yet bound
    std::fs::write(native_path(&w.state, 102), serde_json::to_vec(&n).unwrap()).unwrap();
    assert!(!record(&w, 102, VOICE, "boot1"));
    assert!(!Path::new(&w.restore).exists() || std::fs::read_dir(&w.restore).unwrap().next().is_none());
}

#[test]
fn a_record_is_not_replayed_for_another_directory_and_is_owner_only() {
    let w = world();
    supervisor(&w, 101, "t1z", 1000, HostKind::HerdrCore);
    assert!(record(&w, 101, VOICE, "boot1"));
    let elsewhere = w.root.join("elsewhere");
    std::fs::create_dir_all(&elsewhere).unwrap();
    assert!(matches!(rs::lookup(&w.restore, &pane("t1z", 1000), elsewhere.to_str().unwrap()), Lookup::CwdMismatch(_)));
    assert_eq!(ask(&w, "t1z", 999), Lookup::Missing, "the same address with another creation time is another terminal");
    let mode = std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(w.restore.join(format!("{}.json", pane("t1z", 1000)))).unwrap().permissions());
    assert_eq!(mode & 0o777, 0o600);
}

#[test]
fn the_oldest_panes_make_room_whatever_boot_they_are_from() {
    let w = world();
    for i in 0..=rs::MAX_PANES as u32 {
        supervisor(&w, 1000 + i, &format!("t{i}"), 1, HostKind::HerdrCore);
        assert!(record(&w, 1000 + i, VOICE, if i == 0 { "boot1" } else { "boot2" }));
        std::thread::sleep(std::time::Duration::from_millis(2));
    }
    assert_eq!(std::fs::read_dir(&w.restore).unwrap().count(), rs::MAX_PANES);
    assert_eq!(ask(&w, "t0", 1), Lookup::Missing);
    assert_eq!(found(ask(&w, "t1", 1)).boot, "boot2");
}
