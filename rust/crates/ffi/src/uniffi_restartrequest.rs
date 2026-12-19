//! UniFFI surface of taking over a dead supervisor's switch or model request
//! (rust/crates/terminal-host/src/restart_request.rs). Swift reads nothing here and decides nothing:
//! it hands over the directories and the clock, and applies what comes back.
use std::path::Path;
use tally_core::accounts::conversation_last_ran as lr;
use tally_core::accounts::conversation_pin as cp;
use tally_terminal_host::recovery::Proc;
use tally_terminal_host::restart_request as rr;

#[derive(uniffi::Record)]
pub struct FfiOrphanRequest {
    /// The claim's id, for `restart_request_begin` and `restart_request_finish`.
    pub id: String,
    /// `switch` or `model`.
    pub kind: String,
    /// The request file's text, in the format `tally switch` / `tally model` wrote it.
    pub body: String,
}

/// The requests of dead supervisors for this conversation that this process now owns. Claude only:
/// the request directories belong to the Claude supervisor.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn restart_request_claim(tally_dir: String, pins_dir: String, provider: String, conversation: String, cwd: String, pid: u32, start: String, now_ms: u64) -> Vec<FfiOrphanRequest> {
    if provider != "claude" {
        return vec![];
    }
    // A child that started after the request was written (last-ran) is a newer choice either kind must
    // not undo: those requests are removed, not taken.
    if let lr::Lookup::Found(r) = lr::lookup(Path::new(&pins_dir), &provider, &cwd, &conversation) {
        rr::drop_superseded(Path::new(&tally_dir), &conversation, r.generation);
    }
    // Already settled: the switch request's pin is the record that it was served.
    let served = |kind: rr::Kind, owner: u32, epoch: u64| kind == rr::Kind::Switch && cp::has_request(Path::new(&pins_dir), &provider, &cwd, &format!("{owner}:{epoch}"));
    rr::claim(Path::new(&tally_dir), &conversation, &Proc { pid, start }, now_ms, &served)
        .into_iter()
        .map(|c| FfiOrphanRequest { id: c.id, kind: c.kind.name().into(), body: c.body })
        .collect()
}

/// The claimant is about to start the child.
#[uniffi::export]
pub fn restart_request_begin(tally_dir: String, id: String, pid: u32, start: String) -> bool {
    rr::begin_spawn(Path::new(&tally_dir), &id, &Proc { pid, start })
}

/// The child started (or could not): the result is recorded, then the source files are removed.
#[uniffi::export]
pub fn restart_request_finish(tally_dir: String, id: String, pid: u32, start: String, spawned: bool) -> bool {
    rr::finish(Path::new(&tally_dir), &id, &Proc { pid, start }, spawned)
}

/// Whether the sweep of dead supervisors' requests must leave this file (`switch` or `model`).
#[uniffi::export]
pub fn restart_request_keeps(kind: String, body: String, now_ms: u64) -> bool {
    rr::Kind::parse(&kind).is_some_and(|k| rr::keeps_dead_slot(k, &body, now_ms))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
    const NOW: u64 = 1_800_000_000_000;

    fn dead_pid() -> u32 {
        let mut c = Command::new("/usr/bin/true").spawn().unwrap();
        let pid = c.id();
        c.wait().unwrap();
        pid
    }

    /// A scratch home with a switch and a model request of one dead owner, written at `NOW - 10_000` ms,
    /// and (when given) a last-ran record whose child started at `child_ms`. Returns what the claim hands out.
    fn claimed_kinds(child_ms: Option<u64>) -> Vec<String> {
        let root = std::env::temp_dir().join(format!("c2ffi-{}-{:?}", std::process::id(), child_ms));
        let _ = std::fs::remove_dir_all(&root);
        let (tally, cwd) = (root.join(".tally"), root.join("cwd"));
        std::fs::create_dir_all(&cwd).unwrap();
        let (owner, at) = (dead_pid(), NOW - 10_000);
        std::fs::create_dir_all(tally.join("switch")).unwrap();
        std::fs::create_dir_all(tally.join("model")).unwrap();
        std::fs::write(tally.join("switch").join(owner.to_string()), format!("{at}\nclaude:B\n{ID}\npicker\n")).unwrap();
        std::fs::write(tally.join("model").join(owner.to_string()), format!("{at}\nopus\n\n{ID}\n")).unwrap();
        let pins = tally.join("conversation-pins");
        if let Some(ms) = child_ms {
            lr::record(&pins, "claude", cwd.to_str().unwrap(), ID, "claude:A", None, ms * 1000).unwrap();
        }
        let me = std::process::id();
        let start = tally_terminal_host::proc_tty::start_text(me).unwrap();
        let got = restart_request_claim(tally.display().to_string(), pins.display().to_string(), "claude".into(), ID.into(), cwd.display().to_string(), me, start, NOW);
        let _ = std::fs::remove_dir_all(&root);
        let mut kinds: Vec<String> = got.into_iter().map(|c| c.kind).collect();
        kinds.sort();
        kinds
    }

    #[test]
    fn a_child_that_started_after_the_request_voids_both_kinds() {
        assert_eq!(claimed_kinds(Some(NOW - 5_000)), Vec::<String>::new());
    }

    #[test]
    fn a_child_that_started_before_the_request_leaves_both_kinds_to_be_taken() {
        assert_eq!(claimed_kinds(Some(NOW - 60_000)), vec!["model", "switch"]);
    }

    #[test]
    fn no_last_ran_record_leaves_both_kinds_to_be_taken() {
        assert_eq!(claimed_kinds(None), vec!["model", "switch"]);
    }
}
