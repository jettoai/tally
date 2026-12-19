//! A window's ended turns, from its transcript to `tally session list --json`, with no `--wait` anywhere.
use crate::uniffi_claudestate::*;
use crate::uniffi_sessionlist::{session_list_render, FfiListFormat, FfiListRow};
use crate::uniffi_sessionsend::FfiSendCandidate;
use serde_json::{json, Value};

const START: &str = "1796648400000000"; // 2026-12-07T13:00:00Z in kernel microseconds
const FILE: &str = "/h/projects/p/c.jsonl";

fn record(ty: &str, uuid: &str, parent: &str, at: &str, extra: &str) -> String {
    let parent = if parent.is_empty() { "null".to_string() } else { format!("\"{parent}\"") };
    format!(r#"{{"type":"{ty}","uuid":"{uuid}","parentUuid":{parent},"isSidechain":false,"sessionId":"c","timestamp":"{at}"{extra}}}"#)
}

/// One turn: prompt R, answer A, close D at 13:10:05.250.
fn one_turn() -> Vec<String> {
    vec![
        record("user", "R", "", "2026-12-07T13:10:00.000Z", r#","message":{"role":"user","content":"do it"}"#),
        record("assistant", "A", "R", "2026-12-07T13:10:04.000Z", r#","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}"#),
        record("system", "D", "A", "2026-12-07T13:10:05.250Z", r#","subtype":"turn_duration""#),
    ]
}

/// The status line's report for child 7, in `START`, writing conversation `c`.
fn report(pid: u32) -> Option<String> {
    Some(format!("c\n{pid}\n{START}\n{FILE}\n"))
}

fn tick(window: &ClaudeWindow, lines: Vec<String>, report: Option<String>) -> FfiWindowSnapshot {
    window.observe(input_like(lines, report))
}

fn row(supervisor: u32) -> FfiListRow {
    FfiListRow {
        candidate: FfiSendCandidate {
            address: Some(format!("t{supervisor}")),
            pid: Some(supervisor + 1),
            supervisor_pid: Some(supervisor),
            directory: Some("/Users/a/workspace/tally".into()),
            provider: Some("claude".into()),
            state: Some("idle".into()),
            supervisor_start: Some("S".into()),
            binding_id: None,
        },
        worktree: None,
        send_capabilities: vec![],
        refusal: None,
    }
}

/// A window nobody ever sent to finishes a turn: the transcript's own records alone put `turnsCompleted:1`
/// and the turn's identity and time on its row, while a window that never finished one says null.
#[test]
fn claude_idle_window_shows_completed_turn_without_wait() {
    let running = ClaudeWindow::default();
    assert!(tick(&running, one_turn()[..2].to_vec(), report(7)).turn_ends.is_empty(), "a turn still running has not ended");
    let ends = tick(&ClaudeWindow::default(), one_turn(), report(7)).turn_ends;
    assert_eq!(ends.len(), 1);
    let dir = std::env::temp_dir().join(format!("tally-ffi-turns-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    assert!(claude_turn_progress_commit(dir.to_string_lossy().into(), 4242, "S".into(), ends));
    let json = session_list_render(vec![row(4242), row(4300)], None, dir.to_string_lossy().into(), FfiListFormat::Json, None);
    let v: Value = serde_json::from_str(&json).unwrap();
    let w = |sup: u32| v["windows"].as_array().unwrap().iter().find(|w| w["supervisorPid"] == sup).unwrap().clone();
    assert_eq!((w(4242)["state"].clone(), w(4242)["turnsCompleted"].clone()), (json!("idle"), json!(1)));
    assert_eq!(
        w(4242)["lastTurn"],
        json!({"seq": 1, "conversationId": "c", "turnId": "R", "endedAt": "2026-12-07T13:10:05.250Z", "outcome": "completed", "source": "claude_transcript"})
    );
    assert_eq!((w(4300)["state"].clone(), w(4300)["turnsCompleted"].clone(), w(4300)["lastTurn"].clone()), (json!("idle"), Value::Null, Value::Null));
}

/// The watcher may follow a file it only guessed at (the newest by mtime). Without the status line's
/// own report tying that file to this conversation and this child, nothing in it is this window's turn.
#[test]
fn an_unpaired_transcript_never_counts() {
    let lines = one_turn();
    let wrong = [None, report(8), Some(format!("c\n7\n1\n{FILE}\n")), Some(format!("other\n7\n{START}\n{FILE}\n"))];
    for r in wrong {
        assert!(tick(&ClaudeWindow::default(), lines.clone(), r.clone()).turn_ends.is_empty(), "{r:?}");
    }
    // The right report, but the watcher follows another conversation's file.
    let w = ClaudeWindow::default();
    let snap = w.observe(FfiWindowInput { transcript_file: Some("/h/projects/p/zzz.jsonl".into()), ..input_like(lines, report(7)) });
    assert!(snap.turn_ends.is_empty());
}

fn input_like(lines: Vec<String>, report: Option<String>) -> FfiWindowInput {
    FfiWindowInput {
        child_pid: 7,
        proc_start: Some(START.into()),
        conversation_id: Some("c".into()),
        config_home: "/h".into(),
        now: 1_796_649_100.0,
        registry: Some(FfiRegistry { pid: 7, status: "idle".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
        notice: None,
        login_first_failed_at: None,
        login_last_failed_at: None,
        open_question_since: None,
        hook_lines: vec![],
        transcript_lines: vec![],
        subagent_lines: vec![],
        turn_lines: lines,
        transcript_report: report,
        transcript_file: Some(FILE.into()),
    }
}

fn ended(s: &FfiWindowSnapshot) -> Vec<(String, String, String)> {
    s.turn_ends.iter().map(|e| (e.turn_id.clone(), e.outcome.clone(), e.at.clone())).collect()
}

fn r_done() -> Vec<(String, String, String)> {
    vec![("R".into(), "completed".into(), "2026-12-07T13:10:05.250Z".into())]
}

/// A record the stream cannot place in any turn.
fn stray() -> String {
    record("assistant", "X", "NOPE", "2026-12-07T13:10:06.000Z", r#","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}"#)
}

/// The status line draws after the transcript is bound, so the report can arrive after the lines that
/// ended a turn were read, or after the lines that began it.
#[test]
fn a_late_report_keeps_the_open_turn_chain() {
    let w = ClaudeWindow::default();
    let lines = one_turn();
    assert!(tick(&w, lines[..2].to_vec(), None).turn_ends.is_empty());
    assert_eq!(ended(&tick(&w, lines[2..].to_vec(), report(7))), r_done(), "the close finds its prompt although no report was there for it");
}

#[test]
fn a_late_report_releases_a_held_end_once() {
    let w = ClaudeWindow::default();
    assert!(tick(&w, one_turn(), None).turn_ends.is_empty());
    assert!(tick(&w, vec![stray()], report(8)).turn_ends.is_empty(), "another child's report releases nothing");
    // The right report on a tick with no new line, and on one with an unrelated line: each on a fresh window.
    for extra in [vec![], vec![stray()]] {
        let w = ClaudeWindow::default();
        assert!(tick(&w, one_turn(), None).turn_ends.is_empty());
        assert_eq!(ended(&tick(&w, extra, report(7))), r_done());
        assert!(tick(&w, vec![], report(7)).turn_ends.is_empty(), "released once");
    }
}

fn prompt_and_answer() -> Vec<String> {
    vec![
        record("user", "R2", "", "2026-12-07T13:10:30.000Z", r#","message":{"role":"user","content":"more"}"#),
        record("assistant", "A2", "R2", "2026-12-07T13:10:40.000Z", r#","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}"#),
    ]
}

fn old_close() -> String {
    record("system", "D2", "A2", "2026-12-07T13:11:00.000Z", r#","subtype":"turn_duration""#)
}

fn new_turn() -> Vec<String> {
    vec![
        record("user", "R3", "", "2026-12-07T13:12:00.000Z", r#","message":{"role":"user","content":"again"}"#),
        record("assistant", "A3", "R3", "2026-12-07T13:12:01.000Z", r#","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}"#),
        record("system", "D3", "A3", "2026-12-07T13:12:02.000Z", r#","subtype":"turn_duration""#),
    ]
}

/// What was read from one file (a finished turn held back, another turn still open) must not leak into
/// another file, another child process or another conversation, even when the id stays the same.
#[test]
fn a_source_change_discards_held_ends_and_open_chains() {
    const NEW_START: &str = "1796648500000000"; // 13:01:40, before every record above
    const OTHER_FILE: &str = "/h/projects/q/c.jsonl";
    type Shift = fn(FfiWindowInput) -> FfiWindowInput;
    let folder: Shift = |i| FfiWindowInput { transcript_file: Some(OTHER_FILE.into()), ..i };
    let start: Shift = |i| FfiWindowInput { proc_start: Some(NEW_START.into()), ..i };
    let away: Shift = |i| FfiWindowInput { conversation_id: Some("other".into()), transcript_file: Some("/h/projects/p/other.jsonl".into()), ..i };
    let same: Shift = |i| i;
    // (the ticks that change the source, the shift the window keeps afterwards, the report it then sends)
    let cases: [(&str, Vec<Shift>, Shift, String); 3] = [
        ("same id, another folder", vec![folder], folder, format!("c\n7\n{START}\n{OTHER_FILE}\n")),
        ("same pid, another start", vec![start], start, format!("c\n7\n{NEW_START}\n{FILE}\n")),
        ("away and back", vec![away], same, format!("c\n7\n{START}\n{FILE}\n")),
    ];
    for (name, steps, keep, current) in cases {
        let w = ClaudeWindow::default();
        let mut lines = one_turn();
        lines.extend(prompt_and_answer());
        assert!(w.observe(input_like(lines, None)).turn_ends.is_empty(), "{name}: nothing is paired yet");
        for step in steps {
            assert!(w.observe(step(input_like(vec![], None))).turn_ends.is_empty(), "{name}: the change itself, on an empty tick");
        }
        let now = |lines: Vec<String>| w.observe(keep(input_like(lines, Some(current.clone()))));
        assert!(now(vec![old_close()]).turn_ends.is_empty(), "{name}: neither the held end nor the old open chain survives");
        assert_eq!(ended(&now(new_turn())).iter().map(|e| e.0.as_str()).collect::<Vec<_>>(), ["R3"], "{name}: the current source counts");
    }
}

fn a_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-ffi-report-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn read_through(file: &std::path::Path, reported: &str) -> Vec<(String, String, String)> {
    let report = format!("c\n7\n{START}\n{reported}\n");
    let snap = ClaudeWindow::default().observe(FfiWindowInput { transcript_file: Some(file.to_string_lossy().into()), ..input_like(one_turn(), Some(report)) });
    ended(&snap)
}

/// The report's fourth line is the file the status line drew from. Two files that share a name stem are
/// not one conversation file.
#[test]
fn a_report_for_another_file_with_the_same_stem_does_not_count() {
    let dir = a_dir("stem");
    for side in ["left", "right"] {
        std::fs::create_dir_all(dir.join(side)).unwrap();
        std::fs::write(dir.join(side).join("c.jsonl"), "").unwrap();
    }
    assert!(read_through(&dir.join("left/c.jsonl"), &dir.join("right/c.jsonl").to_string_lossy()).is_empty());
    assert_eq!(read_through(&dir.join("left/c.jsonl"), &dir.join("left/c.jsonl").to_string_lossy()), r_done(), "the same file does");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// A directory reached through a symlink is the same file under another spelling (a plain string
/// comparison would refuse a window whose project directory is a link).
#[test]
fn a_report_through_a_symlink_counts_the_same_file() {
    let dir = a_dir("link");
    std::fs::create_dir_all(dir.join("real")).unwrap();
    std::fs::write(dir.join("real/c.jsonl"), "").unwrap();
    std::os::unix::fs::symlink(dir.join("real"), dir.join("link")).unwrap();
    assert_eq!(read_through(&dir.join("real/c.jsonl"), &dir.join("link/c.jsonl").to_string_lossy()), r_done());
    // A path that is not there is not the file being read, whatever its stem.
    assert!(read_through(&dir.join("real/c.jsonl"), &dir.join("gone/c.jsonl").to_string_lossy()).is_empty());
    std::fs::remove_dir_all(&dir).unwrap();
}

/// A report from a status line that does not say its file (three lines, or a blank fourth) still pairs.
#[test]
fn a_report_without_a_path_still_counts() {
    for report in [format!("c\n7\n{START}\n"), format!("c\n7\n{START}\n\n")] {
        let snap = ClaudeWindow::default().observe(input_like(one_turn(), Some(report.clone())));
        assert_eq!(ended(&snap), r_done(), "{report:?}");
    }
}
