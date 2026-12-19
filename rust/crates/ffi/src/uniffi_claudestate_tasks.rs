//! What the Claude window judge says about background tasks beyond its card: the roster events a
//! tick's lines hold (main transcript and the subagents' own transcripts), and the window's task list
//! as `tally session list --json` prints it (`backgroundTasks`, session-send `tasks.rs`).
use crate::uniffi_claudestate::ClaudeWindow;
use claude_state as cs;
use std::collections::HashMap;
use std::sync::{Arc, PoisonError};
use tally_session_send::tasks::{self, iso8601, ParentTurn, TaskRow};

/// One new line of a subagent's own transcript (`<conversation>/subagents/agent-<id>.jsonl`) and the
/// agent id its file name says. Rust reads it only when the line itself says the same agent wrote it.
#[derive(uniffi::Record)]
pub struct FfiAuthoredLine {
    pub agent_id: String,
    pub line: String,
}

/// Roster events of one tick's transcript lines. `origins` says which root turn each launch line of the
/// main transcript belongs to (`ClaudeTurnStream::take_origins`).
pub(crate) fn line_events(main: &[String], subagents: &[FfiAuthoredLine], origins: &HashMap<String, String>) -> Vec<cs::Event> {
    let origin_of = |uuid: &str| origins.get(uuid).cloned();
    let mut events: Vec<cs::Event> = main.iter().flat_map(|l| cs::transcript_events_with(l, &origin_of, None)).collect();
    events.extend(subagents.iter().flat_map(|s| cs::transcript_events_with(&s.line, &|_| None, Some(&s.agent_id))));
    events
}

fn kind(class: cs::Class) -> &'static str {
    match class {
        cs::Class::Subagent => "subagent",
        cs::Class::Shell => "shell",
        cs::Class::Monitor => "monitor",
        cs::Class::Other => "other",
    }
}

/// The task rows the newest verdict stands behind; None when the roster gave no count, or the list
/// does not account for it (a count-only roll call, an expired Monitor): then the list is unknown.
pub(crate) fn rows_of(snap: &cs::Snapshot) -> Option<Vec<TaskRow>> {
    let rows: Vec<TaskRow> = snap
        .background_tasks
        .iter()
        .filter(|t| !t.expired)
        .map(|t| TaskRow {
            id: t.key.id.clone(),
            kind: kind(t.class).into(),
            started_at: iso8601(t.started_at),
            parent: t.parent.as_ref().map(|p| p.id.clone()),
            parent_turn: t.origin_turn.as_ref().zip(snap.conversation_id.as_ref()).map(|(turn, c)| ParentTurn {
                conversation_id: c.clone(),
                turn_id: turn.clone(),
                seq: None,
            }),
        })
        .collect();
    (snap.background_count? as usize == rows.len()).then_some(rows)
}

/// Brings the window's `<pid>.background-v1` in step with its newest verdict; false when it could not
/// be written (the caller offers it again next tick). A window that has not been observed writes nothing.
#[uniffi::export]
pub fn claude_tasks_publish(state_dir: String, supervisor_pid: u32, supervisor_start: String, window: Arc<ClaudeWindow>) -> bool {
    let inner = window.inner.lock().unwrap_or_else(PoisonError::into_inner);
    let Some((snap, _)) = &inner.last else { return true };
    tasks::publish(std::path::Path::new(&state_dir), supervisor_pid, &supervisor_start, rows_of(snap)).is_ok()
}

/// The address of the supervised window this one was started inside, frozen on the first call
/// (session-send `lineage.rs`). `env_*` are what the window's own environment names; the live start
/// is that pid's start time read from the kernel now.
#[uniffi::export]
pub fn lineage_claim_parent(
    state_dir: String, supervisor_pid: u32, owner: String, env_pid: Option<u32>, env_start: Option<String>, env_pid_live_start: Option<String>,
) -> Option<String> {
    tally_session_send::lineage::claim_parent(
        std::path::Path::new(&state_dir), supervisor_pid, &owner, env_pid, env_start.as_deref(), env_pid_live_start.as_deref(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::uniffi_claudestate::{FfiBackground, FfiRegistry, FfiWindowInput};

    fn input(transcript_lines: Vec<String>, subagent_lines: Vec<FfiAuthoredLine>) -> FfiWindowInput {
        FfiWindowInput {
            child_pid: 7,
            proc_start: None,
            conversation_id: Some("c".into()),
            config_home: "/h".into(),
            now: cs::parse_timestamp("2026-12-07T10:10:00.000Z").unwrap(),
            registry: Some(FfiRegistry { pid: 7, status: "idle".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
            notice: None,
            login_first_failed_at: None,
            login_last_failed_at: None,
            open_question_since: None,
            hook_lines: vec![],
            transcript_lines,
            subagent_lines,
            turn_lines: vec![],
            transcript_report: None,
            transcript_file: None,
        }
    }

    fn line(extra: &str, secs: u32) -> String {
        format!(r#"{{"type":"user","timestamp":"2026-12-07T10:00:{secs:02}.000Z",{extra}}}"#)
    }

    /// A subagent a1 started from the main transcript; inside it a background Bash b9 (its own
    /// transcript) is started. The list the window publishes names both, b9 pointing at a1.
    #[test]
    fn a_subagents_own_task_is_listed_under_it() {
        let main = line(r#""uuid":"u1","toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"a1"}"#, 1);
        let sub = |agent: &str, task: &str| FfiAuthoredLine {
            agent_id: "a1".into(),
            line: line(&format!(r#""uuid":"s-{task}","isSidechain":true,"agentId":"{agent}","toolUseResult":{{"backgroundTaskId":"{task}"}}"#), 2),
        };
        let window = ClaudeWindow::default();
        let snap = window.observe(input(vec![main], vec![sub("a1", "b9"), sub("a2", "b8")]));
        assert_eq!(snap.background, FfiBackground::Present);
        let inner = window.inner.lock().unwrap();
        let mut tasks: Vec<(String, Option<String>)> = inner.last.as_ref().unwrap().0.background_tasks.iter().map(|t| (t.key.id.clone(), t.parent.as_ref().map(|p| p.id.clone()))).collect();
        tasks.sort();
        assert_eq!(tasks, vec![("a1".to_string(), None), ("b9".to_string(), Some("a1".to_string()))], "b8 was written by a2, not the file's agent");
    }

    #[test]
    fn the_list_is_unknown_unless_the_roster_gave_a_count_it_accounts_for() {
        let dir = std::env::temp_dir().join(format!("tally-ffi-bgtasks-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let window = ClaudeWindow::new();
        let publish = |w: &Arc<ClaudeWindow>| claude_tasks_publish(dir.to_string_lossy().into(), 4242, "S".into(), w.clone());
        assert!(publish(&window), "never observed: nothing to write");
        assert!(!tasks::path(&dir, 4242).exists());
        // The registry says `shell` but no roll call has counted: Present with no number, so unknown.
        let mut i = input(vec![], vec![]);
        i.registry.as_mut().unwrap().status = "shell".into();
        window.observe(i);
        assert!(publish(&window));
        assert_eq!(tasks::read(&dir, 4242, "S"), Some(None));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
