//! `newest_subagent_write` (jettoai/tally#28): `model-calls/` is invisible, everything else under
//! `<stem>/subagents/` still counts. Expected values are the mtimes the fixtures set, not a second
//! run of the same walk.
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tally_core::subagent_activity::{census_releases_move, newest_subagent_write, newest_writes_by_class, CensusOverride};

static N: AtomicUsize = AtomicUsize::new(0);

struct Session {
    root: PathBuf,
}

impl Session {
    fn new() -> Session {
        let root = std::env::temp_dir()
            .join(format!("tally-subagent-activity-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("session.jsonl"), "{}").unwrap();
        Session { root }
    }
    fn transcript(&self) -> PathBuf {
        self.root.join("session.jsonl")
    }
    /// A file under `session/` last written at `at` (seconds after the epoch).
    fn put(&self, rel: &str, at: u64) {
        let p = self.root.join("session").join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, "{}").unwrap();
        stamp(&p, at);
    }
    fn newest(&self, since: u64) -> Option<SystemTime> {
        newest_subagent_write(&self.transcript(), t(since))
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn t(secs: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(secs)
}

fn stamp(p: &Path, at: u64) {
    File::open(p).unwrap().set_modified(t(at)).unwrap();
}

#[test]
fn model_call_record_alone_is_not_activity() {
    let s = Session::new();
    s.put("subagents/model-calls/calls.jsonl.record", 5_000);
    assert_eq!(s.newest(0), None);
}

#[test]
fn files_nested_deeper_under_model_calls_are_not_activity() {
    let s = Session::new();
    s.put("subagents/model-calls/a/b/agent-x.jsonl", 5_000);
    assert_eq!(s.newest(0), None);
}

#[test]
fn an_empty_model_calls_directory_and_empty_subdirectories_are_not_activity() {
    let s = Session::new();
    fs::create_dir_all(s.root.join("session/subagents/model-calls")).unwrap();
    fs::create_dir_all(s.root.join("session/subagents/workflows/wf_1")).unwrap();
    assert_eq!(s.newest(0), None);
}

#[test]
fn an_unrelated_jsonl_still_counts() {
    let s = Session::new();
    s.put("subagents/other.jsonl", 5_000);
    assert_eq!(s.newest(0), Some(t(5_000)));
}

#[test]
fn a_fresher_model_call_does_not_hide_an_older_real_agent() {
    let s = Session::new();
    s.put("subagents/agent-a1.jsonl", 3_000);
    s.put("subagents/model-calls/calls.jsonl.record", 9_000);
    assert_eq!(s.newest(0), Some(t(3_000)));
}

#[test]
fn agent_sidecar_and_workflow_journal_count_and_the_largest_wins() {
    let s = Session::new();
    s.put("subagents/agent-a1.meta.json", 1_000);
    s.put("subagents/workflows/wf_1/agent-a2.jsonl", 2_000);
    s.put("subagents/workflows/wf_1/journal.jsonl", 4_000);
    assert_eq!(s.newest(0), Some(t(4_000)));
}

#[test]
fn the_window_is_strictly_after_since() {
    let s = Session::new();
    s.put("subagents/agent-a1.jsonl", 3_000);
    assert_eq!(s.newest(3_000), None, "mtime == since is excluded");
    assert_eq!(s.newest(3_001), None, "an earlier child's write is excluded");
    assert_eq!(s.newest(2_999), Some(t(3_000)));
}

#[test]
fn hidden_entries_are_skipped() {
    let s = Session::new();
    s.put("subagents/.hidden.jsonl", 5_000);
    s.put("subagents/.dir/agent-a1.jsonl", 6_000);
    assert_eq!(s.newest(0), None);
}

#[test]
fn a_directory_named_like_an_agent_file_does_not_count() {
    let s = Session::new();
    let dir = s.root.join("session/subagents/agent-a1.jsonl");
    fs::create_dir_all(&dir).unwrap();
    stamp(&dir, 5_000);
    assert_eq!(s.newest(0), None);
}

#[test]
fn symlinks_are_not_followed() {
    let s = Session::new();
    s.put("subagents/real/agent-a1.jsonl", 1_000);
    let outside = s.root.join("elsewhere");
    fs::create_dir_all(&outside).unwrap();
    fs::write(outside.join("agent-b.jsonl"), "{}").unwrap();
    stamp(&outside.join("agent-b.jsonl"), 9_000);
    std::os::unix::fs::symlink(&outside, s.root.join("session/subagents/link")).unwrap();
    std::os::unix::fs::symlink(outside.join("agent-b.jsonl"), s.root.join("session/subagents/agent-l.jsonl")).unwrap();
    assert_eq!(s.newest(0), Some(t(1_000)));
}

#[test]
fn a_missing_tree_is_none_and_a_tree_that_appears_later_is_seen() {
    let s = Session::new();
    assert_eq!(s.newest(0), None);
    s.put("subagents/agent-a1.jsonl", 7_000);
    assert_eq!(s.newest(0), Some(t(7_000)));
}

#[test]
fn a_pre_epoch_since_means_every_write() {
    let s = Session::new();
    s.put("subagents/agent-a1.jsonl", 100);
    let long_ago = UNIX_EPOCH - Duration::from_secs(62_135_769_600);
    assert_eq!(newest_subagent_write(&s.transcript(), long_ago), Some(t(100)));
}

// jettoai/tally#28, second half: what a pin move may be released by.

#[test]
fn writes_are_classed_as_agent_work_or_something_nobody_has_classified() {
    let s = Session::new();
    s.put("subagents/agent-a1.jsonl", 5_000);
    s.put("subagents/workflows/wf_1/journal.jsonl", 6_000);
    s.put("subagents/plugin-x/record.jsonl", 7_000);
    s.put("subagents/model-calls/calls.jsonl.record", 9_000);
    let w = newest_writes_by_class(&s.transcript(), t(0)).unwrap();
    assert_eq!(w.work, Some(t(6_000)), "the workflow journal is newer than the agent file");
    assert_eq!(w.other, Some((t(7_000), PathBuf::from("plugin-x/record.jsonl"))), "model-calls counts as neither");
}

#[test]
fn an_agent_sidecar_is_work_and_a_look_alike_name_is_not() {
    let s = Session::new();
    s.put("subagents/agent-a1.meta.json", 5_000);
    s.put("subagents/agent-a1.txt", 6_000);
    s.put("subagents/notes-agent-a1.jsonl", 7_000);
    let w = newest_writes_by_class(&s.transcript(), t(0)).unwrap();
    assert_eq!(w.work, Some(t(5_000)));
    assert_eq!(w.other, Some((t(7_000), PathBuf::from("notes-agent-a1.jsonl"))));
}

#[test]
fn only_writes_after_since_are_classed_and_nothing_there_is_nothing() {
    let s = Session::new();
    s.put("subagents/agent-a1.jsonl", 5_000);
    s.put("subagents/plugin-x/record.jsonl", 5_000);
    let w = newest_writes_by_class(&s.transcript(), t(5_000)).unwrap();
    assert_eq!((w.work, w.other), (None, None), "strictly after, like the walk it splits");
    let none = Session::new();
    assert_eq!((newest_writes_by_class(&none.transcript(), t(0)).unwrap().work, newest_writes_by_class(&none.transcript(), t(0)).unwrap().other), (None, None));
}

/// A subtree the scan cannot read hides writes it cannot see: "nothing unclassified was written" is unknown, not quiet.
#[test]
fn an_unreadable_subtree_makes_classed_scan_unknown() {
    use std::os::unix::fs::PermissionsExt;
    let s = Session::new();
    s.put("subagents/plugin-x/record.jsonl", 7_000);
    s.put("subagents/workflows/wf_1/agent-a1.jsonl", 6_000);
    let locked = s.root.join("session/subagents/workflows/wf_1");
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
    let denied = fs::read_dir(&locked).map(|_| ()).map_err(|e| e.kind());
    let unreadable_walk = newest_subagent_write(&s.transcript(), t(0));
    let scan = newest_writes_by_class(&s.transcript(), t(0));
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(denied, Err(std::io::ErrorKind::PermissionDenied), "fixture: this account must not bypass file modes");
    assert_eq!(unreadable_walk, Some(t(7_000)), "the plain walk still sees the readable write");
    assert_eq!(scan, None, "the classed scan must not call a half-read tree quiet");
}

#[test]
fn a_non_directory_subagent_root_makes_classed_scan_unknown() {
    let s = Session::new();
    fs::create_dir_all(s.root.join("session")).unwrap();
    fs::write(s.root.join("session/subagents"), "{}").unwrap();
    assert_eq!(newest_writes_by_class(&s.transcript(), t(0)), None);
}

fn releasing() -> CensusOverride {
    CensusOverride {
        census_current: true,
        live: 0,
        background: Some(0),
        census_updated_at: 1_000.2,
        boundary: 1_000.9,
        turn_ended: true,
        tool_call_open: false,
        newest_work_write_after_boundary: None,
    }
}

#[test]
fn an_empty_current_census_over_a_finished_turn_releases_the_move() {
    assert!(census_releases_move(&releasing()));
}

/// Each reading on its own: take the one condition away from the releasing case and it holds again.
#[test]
fn every_single_missing_reading_holds_the_move() {
    let cases: [(&str, fn(&mut CensusOverride)); 8] = [
        ("census from a previous child", |f| f.census_current = false),
        ("a subagent still listed", |f| f.live = 1),
        ("no roll call has counted background work", |f| f.background = None),
        ("background work counted", |f| f.background = Some(2)),
        ("census written before the boundary's second", |f| f.census_updated_at = 999.9),
        ("transcript does not say the turn is over", |f| f.turn_ended = false),
        ("a tool call is open", |f| f.tool_call_open = true),
        ("agent work written after the boundary", |f| f.newest_work_write_after_boundary = Some(1_001.0)),
    ];
    for (what, break_it) in cases {
        let mut f = releasing();
        break_it(&mut f);
        assert!(!census_releases_move(&f), "{what}");
    }
}

/// The roster has whole-second resolution: one written inside the boundary's own second covers it.
#[test]
fn a_census_written_in_the_boundarys_own_second_covers_it() {
    let mut f = releasing();
    f.census_updated_at = 1_000.0;
    assert!(census_releases_move(&f));
    f.census_updated_at = 999.999;
    assert!(!census_releases_move(&f));
}
