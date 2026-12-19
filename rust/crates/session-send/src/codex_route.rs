//! Whether a supervised Codex window can be reached by `codex queue`, decided once for every caller
//! (`tally session list`, `tally status`, `tally message`, `ty`). Swift reads the files and the process
//! table and hands the facts here; nothing in this module touches a file or a process.
//!
//! A queued message needs a thread and a home, not a terminal. So this route never looks at `inputTTY`
//! or at the window-status verdict (both are the typing path's): a window whose terminal was withdrawn
//! still has a thread, and so can still be messaged. `Facts` carries no terminal field on purpose.
//!
//! The root rule is shared with the hook that builds the binding and the observer that follows it, so
//! the three cannot disagree about which thread is the window's own.

use crate::machine::uuid_shape;
use crate::native::Stamp;
use serde_json::Value;

/// The recorded registration of the window's supervisor generation (`<pid>.monitoring`).
#[derive(Clone, Copy, Debug)]
pub struct Registration<'a> {
    pub home: &'a str,
    pub nonce: &'a str,
    /// The supervisor process is still the one that registered.
    pub supervisor_current: bool,
    /// The child as recorded; None before the supervisor published one.
    pub child: Option<Stamp>,
    /// The kernel start of `child.pid` read now; None when no such process.
    pub child_started_at_now: Option<i64>,
}

/// The child's binding (`<pid>.codex-binding`), written by its SessionStart or UserPromptSubmit hook.
#[derive(Clone, Copy, Debug)]
pub struct Binding<'a> {
    pub nonce: &'a str,
    pub session_id: &'a str,
    pub transcript_path: &'a str,
}

/// The rollout the binding names, as the file system says it is.
#[derive(Clone, Copy, Debug)]
pub struct Rollout<'a> {
    /// The path resolves under `<home>/sessions` or `<home>/archived_sessions`.
    pub under_home: bool,
    pub exists: bool,
    /// The first line of the file; None when it cannot be read.
    pub first_line: Option<&'a str>,
}

#[derive(Clone, Copy, Debug)]
pub struct Facts<'a> {
    pub registration: Option<Registration<'a>>,
    pub binding: Option<Binding<'a>>,
    pub rollout: Rollout<'a>,
    /// The arguments the window was launched with (`<pid>.launch`), as recorded.
    pub launch_args: &'a [String],
    /// A hand-off or a clear is reopening the window (its window record says `transitioning`): the thread is
    /// about to change, so a message queued now would land on the one being left.
    pub transitioning: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum NotReady {
    /// No conversation is bound to this window: nobody has answered in it yet (or its hook never ran).
    NoThreadYet,
    /// The rollout's first record is not this window's own thread (sub-agent, `exec`, another client's thread).
    RootRejected,
    /// The binding is another generation's, or names a file that is not this thread's rollout.
    BindingStale,
    /// No registered supervisor and child are running as recorded.
    ChildGone,
    /// The rollout the binding names is not there to read.
    RolloutMissing,
    /// The window is being cleared or handed to another account: its thread is about to change.
    Transitioning,
}

impl NotReady {
    pub fn code(self) -> &'static str {
        match self {
            NotReady::NoThreadYet => "no_thread_yet",
            NotReady::RootRejected => "root_rejected",
            NotReady::BindingStale => "binding_stale",
            NotReady::ChildGone => "child_gone",
            NotReady::RolloutMissing => "rollout_missing",
            NotReady::Transitioning => "transition_in_progress",
        }
    }

    /// What a caller is told, true for this reason and no other.
    pub fn note(self) -> &'static str {
        match self {
            NotReady::NoThreadYet => "This Codex window has no conversation yet, so a message has no thread to be queued into. Send its first prompt first (tally type codex, or type it in the window). Nothing was sent.",
            NotReady::RootRejected => "This window's thread was not started by this window's own Codex (a sub-agent, an exec run, or a thread another client opened and this window did not resume), so Tally will not queue into it. Nothing was sent.",
            NotReady::BindingStale => "This window's conversation binding belongs to another generation of the window or names a file that is not that thread's rollout. Let its next turn finish and run tally session list again. Nothing was sent.",
            NotReady::ChildGone => "This Codex window's supervisor or Codex process is no longer running as registered. Reopen the window through Tally. Nothing was sent.",
            NotReady::RolloutMissing => "This window's conversation is bound but its rollout file cannot be read. Check tally session list again in a moment. Nothing was sent.",
            NotReady::Transitioning => "This Codex window is being cleared or handed to another account, so its conversation is about to change. Try again once it has reopened. Nothing was sent.",
        }
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Route {
    Ready { home: String, thread: String },
    NotReady(NotReady),
}

/// THE ROOT RULE, one function for the hook that builds the binding, the observer and this route.
/// `first_line` is the rollout's first record. It must be a `session_meta` naming this very thread
/// (`id` and `session_id` both) with no parent, and its `source` must be `cli`, or `vscode` for a thread
/// another client (Claude Code's Codex plugin) opened that this window resumed: the launch said
/// `resume <this thread>`. Anything else (`exec`, a sub-agent's object, a missing source) is refused.
pub fn root_accepted(first_line: &str, session_id: &str, launch_args: &[String]) -> bool {
    let Ok(Value::Object(root)) = serde_json::from_str::<Value>(first_line) else { return false };
    let Some(Value::Object(meta)) = root.get("payload") else { return false };
    let text = |key: &str| meta.get(key).and_then(Value::as_str);
    let parentless = matches!(meta.get("parent_thread_id"), None | Some(Value::Null));
    if root.get("type").and_then(Value::as_str) != Some("session_meta")
        || text("id") != Some(session_id)
        || text("session_id") != Some(session_id)
        || !parentless
    {
        return false;
    }
    match text("source") {
        Some("cli") => true,
        Some("vscode") => resumes(launch_args, session_id),
        _ => false,
    }
}

/// `codex resume <thread>`: the window was opened on exactly this thread.
fn resumes(launch_args: &[String], session_id: &str) -> bool {
    launch_args.first().map(String::as_str) == Some("resume")
        && launch_args.get(1).is_some_and(|id| id.eq_ignore_ascii_case(session_id))
}

pub fn route(facts: &Facts) -> Route {
    let not = |why| Route::NotReady(why);
    let Some(reg) = facts.registration else { return not(NotReady::ChildGone) };
    let child_current = reg.child.is_some_and(|c| reg.child_started_at_now == Some(c.started_at));
    if !reg.supervisor_current || !child_current {
        return not(NotReady::ChildGone);
    }
    if facts.transitioning {
        return not(NotReady::Transitioning);
    }
    let Some(binding) = facts.binding else { return not(NotReady::NoThreadYet) };
    if binding.nonce != reg.nonce || !uuid_shape(binding.session_id) || !facts.rollout.under_home || !named_for(binding) {
        return not(NotReady::BindingStale);
    }
    if !facts.rollout.exists {
        return not(NotReady::RolloutMissing);
    }
    let Some(first) = facts.rollout.first_line else { return not(NotReady::RolloutMissing) };
    if !root_accepted(first, binding.session_id, facts.launch_args) {
        return not(NotReady::RootRejected);
    }
    Route::Ready { home: reg.home.to_string(), thread: binding.session_id.to_string() }
}

/// The rollout's file name ends `-<thread>.jsonl`, which is how Codex names a thread's file.
fn named_for(binding: Binding) -> bool {
    let file = binding.transcript_path.rsplit('/').next().unwrap_or("").to_ascii_lowercase();
    file.ends_with(&format!("-{}.jsonl", binding.session_id.to_ascii_lowercase()))
}

/// What a queued message came to, read back from the target's own rollout.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Receipt {
    /// A turn Codex started on its own account of a queued message (`turn_trigger: "queue"`) whose
    /// user message is exactly what was queued.
    Delivered { turn_id: String },
    /// Nothing of the kind yet: the target may be busy or idle and not yet have taken it.
    Pending,
}

/// `appended` is what the rollout gained since just before the queue call; `expected` is the text that was
/// queued (trust prefix included). Only trailing whitespace may differ: Codex may or may not keep a final newline.
pub fn receipt(appended: &str, expected: &str) -> Receipt {
    let mut queued_turns: Vec<String> = Vec::new();
    for line in appended.lines() {
        let Ok(Value::Object(record)) = serde_json::from_str::<Value>(line) else { continue };
        let Some(Value::Object(payload)) = record.get("payload") else { continue };
        if record.get("type").and_then(Value::as_str) != Some("event_msg") {
            continue;
        }
        match payload.get("type").and_then(Value::as_str) {
            Some("task_started") => {
                let attribution = payload.get("turn_attribution");
                let trigger = attribution.and_then(|a| a.get("turn_trigger")).and_then(Value::as_str);
                let turn = attribution.and_then(|a| a.get("turn_id")).and_then(Value::as_str);
                if let (Some("queue"), Some(turn)) = (trigger, turn) {
                    queued_turns.push(turn.to_string());
                }
            }
            Some("item_completed") => {
                let turn = payload.get("turn_id").and_then(Value::as_str);
                let item = payload.get("item");
                if item.and_then(|i| i.get("type")).and_then(Value::as_str) == Some("UserMessage")
                    && turn.is_some_and(|t| queued_turns.iter().any(|q| q == t))
                    && user_text(item).trim_end() == expected.trim_end()
                {
                    return Receipt::Delivered { turn_id: turn.unwrap_or_default().to_string() };
                }
            }
            _ => {}
        }
    }
    Receipt::Pending
}

fn user_text(item: Option<&Value>) -> String {
    item.and_then(|i| i.get("content"))
        .and_then(Value::as_array)
        .map(|parts| parts.iter().filter_map(|p| p.get("text").and_then(Value::as_str)).collect::<String>())
        .unwrap_or_default()
}
