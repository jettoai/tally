//! `tally claude` in two herdr Core panes of one directory after a reboot (the 2026-12-12 voice
//! case): each pane resumes its own full conversation, one writer per conversation, and a pane whose
//! record cannot be shown to be its own resumes nothing. A fake core answers on a socket; the provider
//! is a recorded argv (`log`), never a real Claude.
mod common;
use common::herdr_core_fake::*;
use common::scratch;
use std::path::PathBuf;
use std::sync::{Barrier, Mutex};
use tally_terminal_host::host::{native_path, HostKind, Native};
use tally_terminal_host::proc_tty::start_text;
use tally_terminal_host::recovery::{self, AccountChoice, Conflict, Proc};
use tally_terminal_host::restore_store::{self as rs, PaneStart, Window};
use tally_terminal_host::resume_claim::{self, Claim, Outcome, Resumed};

const VOICE: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";

struct H {
    state: PathBuf,
    restore: PathBuf,
    claims: PathBuf,
    socket: String,
    cwd: String,
    sock: PathBuf,
    core: Option<Core>,
}

fn core_with(id: &'static str, sock: &std::path::Path) -> Core {
    let term = |address, pid| Term { address, name: None, pid: Some(pid), live: true };
    start(sock, Fixture { core_id: id, terminals: vec![term("t1z", PROGRAM), term("t20", 9002)], ..fixture() })
}

/// A directory and a core with two terminals in it, `t1z` and `t20`, and nothing recorded yet.
fn bare() -> H {
    let root = scratch("claim");
    let (state, cwd, sock) = (root.join("state"), root.join("voice"), root.join("core.sock"));
    std::fs::create_dir_all(&state).unwrap();
    std::fs::create_dir_all(&cwd).unwrap();
    H { restore: root.join("restore"), claims: root.join("claims"), socket: sock.display().to_string(), cwd: cwd.to_str().unwrap().into(), core: Some(core_with("core-1", &sock)), sock, state }
}

/// The same, after each of the two panes ran a conversation before the reboot.
fn home() -> H {
    let h = bare();
    ran(&h, 11, "t1z", CREATED, VOICE);
    ran(&h, 12, "t20", CREATED, OTHER);
    h
}

/// Before the reboot: supervisor `pid` ran `conversation` in terminal `address`, created at `created`.
fn ran(h: &H, pid: u32, address: &str, created: u64, conversation: &str) {
    let n = Native {
        version: 1,
        supervisor_pid: pid,
        supervisor_start: format!("start{pid}"),
        kind: HostKind::HerdrCore,
        socket: Some(h.socket.clone()),
        terminal: Some(address.into()),
        workspace: None,
        core_id: Some("core-1".into()),
        terminal_pid: Some(pid + 1),
        created_ms: Some(created),
        tty: Some(TTY.into()),
    };
    std::fs::write(native_path(&h.state, pid), serde_json::to_vec(&n).unwrap()).unwrap();
    std::fs::write(h.state.join(format!("{pid}.launch")), format!(r#"{{"cwd":"{}","args":["--model","opus"]}}"#, h.cwd)).unwrap();
    let w = Window { provider: "claude", conversation, account: "acct", supervisor_pid: pid, supervisor_start: &format!("start{pid}") };
    assert!(rs::record(&h.restore, &h.state, &w, "boot1").unwrap());
}

enum Ran {
    Spawned(Claim),
    Join(String),
    Pending(String),
    Declined(String),
    Unbound,
}

/// What `tally claude` does in terminal `terminal` after the reboot, in the order the Swift entry
/// does it: the pane's own record, the lock, then (only holding it) the provider's argv in `log`.
fn tally_claude(h: &H, terminal: &str, me: &Proc, resumable: &[String], log: &Mutex<Vec<Vec<String>>>) -> Ran {
    let (conversation, args) = match rs::pane_start(&h.restore, &h.state, terminal, &h.socket, SUP, TTY, &h.cwd, resumable, &[], true, &[], &WORLD) {
        PaneStart::Resume { conversation, args, .. } => (conversation, args),
        PaneStart::Declined(why) => return Ran::Declined(why),
        PaneStart::Held(_) => panic!("a launch that takes the lock leaves the live holder to it"),
        PaneStart::Unbound => return Ran::Unbound,
    };
    match resume_claim::claim(&h.claims, &h.state, "claude", &conversation, me) {
        Outcome::Held(c) => {
            let argv = ["claude".to_string(), "--resume".into(), conversation].into_iter().chain(args).collect();
            log.lock().unwrap().push(argv);
            Ran::Spawned(c)
        }
        Outcome::Join(at) if recovery::resume_conflict(true, false, true) == Conflict::Fresh => {
            log.lock().unwrap().push(vec!["claude".into()]);
            Ran::Join(at)
        }
        Outcome::Join(at) => Ran::Join(at),
        Outcome::Pending(why) => Ran::Pending(why),
    }
}

fn both() -> Vec<String> {
    vec![VOICE.into(), OTHER.into()]
}

fn me(pid: u32) -> Proc {
    Proc { pid, start: format!("me{pid}") }
}

fn spawns(log: &Mutex<Vec<Vec<String>>>) -> Vec<Vec<String>> {
    log.lock().unwrap().clone()
}

#[test]
fn two_panes_asked_in_reverse_order_each_resume_their_own_full_id_and_nothing_else_starts() {
    let h = home();
    let log = Mutex::new(vec![]);
    let (b, a) = (tally_claude(&h, "t20", &me(21), &both(), &log), tally_claude(&h, "t1z", &me(22), &both(), &log));
    assert!(matches!((a, b), (Ran::Spawned(_), Ran::Spawned(_))));
    let strings = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(spawns(&log), vec![strings(&["claude", "--resume", OTHER, "--model", "opus"]), strings(&["claude", "--resume", VOICE, "--model", "opus"])]);
}

#[test]
fn a_conversation_another_window_already_holds_starts_nothing_and_names_that_window() {
    let h = home();
    let pid = std::process::id();
    let sidecar = format!(r#"{{"address":"t5","supervisorPid":{pid},"supervisorStart":"{}","conversationId":"{VOICE}"}}"#, start_text(pid).unwrap());
    std::fs::write(h.state.join(format!("{pid}.send-address-v1.json")), sidecar).unwrap();
    let log = Mutex::new(vec![]);
    assert!(matches!(tally_claude(&h, "t1z", &me(21), &both(), &log), Ran::Join(at) if at == "t5"));
    assert_eq!(spawns(&log), Vec::<Vec<String>>::new(), "a start with or without a selector would be a second writer");
    assert_eq!(recovery::resume_conflict(true, false, true), Conflict::Report);
}

#[test]
fn two_launches_racing_for_one_conversation_start_exactly_one_writer() {
    let h = home();
    for round in 0..30 {
        let claims = h.claims.join(format!("r{round}"));
        let gate = Barrier::new(2);
        let (gate, claims, state) = (&gate, &claims, &h.state);
        let results: Vec<Outcome> = std::thread::scope(|s| {
            let go = |n: u32| {
                s.spawn(move || {
                    gate.wait();
                    resume_claim::claim(claims, state, "claude", VOICE, &me(n))
                })
            };
            let (x, y) = (go(31), go(32));
            vec![x.join().unwrap(), y.join().unwrap()]
        });
        let held = results.iter().filter(|r| matches!(r, Outcome::Held(_))).count();
        assert_eq!(held, 1, "round {round}: {results:?}");
        assert!(results.iter().any(|r| matches!(r, Outcome::Pending(_))), "the loser says it is pending: {results:?}");
    }
}

#[test]
fn a_launcher_that_died_after_spawning_cannot_be_retried_until_its_provider_is_gone() {
    let h = home();
    let mut provider = std::process::Command::new("/bin/sleep").arg("600").spawn().unwrap();
    let child = Proc { pid: provider.id(), start: start_text(provider.id()).unwrap() };
    let Outcome::Held(first) = resume_claim::claim(&h.claims, &h.state, "claude", VOICE, &me(41)) else { panic!("the first launch holds it") };
    resume_claim::note_child(&h.claims, "claude", VOICE, &me(41), child.clone());
    drop(first); // the launcher dies: its lock goes, its provider does not
    let blocked = resume_claim::claim(&h.claims, &h.state, "claude", VOICE, &me(42));
    assert!(matches!(&blocked, Outcome::Pending(why) if why.contains(&child.pid.to_string())), "{blocked:?}");
    provider.kill().unwrap();
    provider.wait().unwrap();
    assert!(matches!(resume_claim::claim(&h.claims, &h.state, "claude", VOICE, &me(42)), Outcome::Held(_)));
}

#[test]
fn a_supervisor_that_execs_itself_is_not_its_own_rival() {
    let h = home();
    let pid = std::process::id();
    let sidecar = format!(r#"{{"address":"t5","supervisorPid":{pid},"supervisorStart":"{}","conversationId":"{VOICE}"}}"#, start_text(pid).unwrap());
    std::fs::write(h.state.join(format!("{pid}.send-address-v1.json")), sidecar).unwrap();
    let itself = Proc { pid, start: start_text(pid).unwrap() };
    assert!(matches!(resume_claim::claim(&h.claims, &h.state, "claude", VOICE, &itself), Outcome::Held(_)));
}

#[test]
fn a_new_core_generation_declines_the_old_record_and_starts_nothing() {
    let mut h = home();
    drop(h.core.take());
    std::thread::sleep(std::time::Duration::from_millis(100));
    std::fs::remove_file(&h.sock).unwrap();
    h.core = Some(core_with("core-2", &h.sock));
    let log = Mutex::new(vec![]);
    let Ran::Declined(why) = tally_claude(&h, "t1z", &me(21), &both(), &log) else { panic!("a record of another core is not this pane's") };
    assert!(why.contains("herdr core is not the one") && why.contains(VOICE), "{why}");
    assert!(spawns(&log).is_empty());
}

#[test]
fn panes_whose_terminals_were_created_again_neither_get_the_others_conversation() {
    let h = bare();
    // What each pane ran is recorded under the creation time it had; the core now says another one.
    ran(&h, 13, "t1z", CREATED + 1, VOICE);
    ran(&h, 14, "t20", CREATED + 2, OTHER);
    for (terminal, own, other) in [("t1z", VOICE, OTHER), ("t20", OTHER, VOICE)] {
        let log = Mutex::new(vec![]);
        let Ran::Declined(why) = tally_claude(&h, terminal, &me(21), &both(), &log) else { panic!("{terminal} must not resume") };
        assert!(why.contains(own) && !why.contains(other) && why.contains("created again"), "{why}");
        assert!(spawns(&log).is_empty());
    }
}

#[test]
fn a_conversation_without_a_transcript_and_a_pane_that_ended_normally_resume_nothing() {
    let h = home();
    let log = Mutex::new(vec![]);
    let Ran::Declined(why) = tally_claude(&h, "t1z", &me(21), &[OTHER.to_string()], &log) else { panic!("no transcript, no resume") };
    assert!(why.contains("transcript") && why.contains(VOICE), "{why}");
    rs::retire(&h.restore, &h.state, 11, "start11");
    assert!(matches!(tally_claude(&h, "t1z", &me(21), &both(), &log), Ran::Unbound), "an ended pane has nothing to come back to");
    assert!(spawns(&log).is_empty());
}

/// C2 (ddc3668): a launch that takes no lock (`--no-handoff`, `--account`, a bare fallback) still must
/// not become a second writer of the pane's own conversation. Two shapes of evidence: a live window's
/// sidecar, and the live conversations the caller already read (a Claude nobody supervises).
#[test]
fn a_pane_whose_conversation_a_live_window_writes_starts_nothing_whatever_the_supervision() {
    let h = home();
    let ask = |live: &[String]| rs::pane_start(&h.restore, &h.state, "t1z", &h.socket, SUP, TTY, &h.cwd, &both(), live, false, &[], &WORLD);
    assert!(matches!(ask(&[]), PaneStart::Resume { ref conversation, .. } if conversation == VOICE), "control: nothing holds it");
    assert_eq!(ask(&[VOICE.to_string()]), PaneStart::Held(VOICE.into()), "an unsupervised live Claude");
    assert!(matches!(ask(&[OTHER.to_string()]), PaneStart::Resume { .. }), "another pane's conversation being live is not this one's");
    let pid = std::process::id();
    let sidecar = format!(r#"{{"address":"t5","supervisorPid":{pid},"supervisorStart":"{}","conversationId":"{VOICE}"}}"#, start_text(pid).unwrap());
    std::fs::write(h.state.join(format!("{pid}.send-address-v1.json")), sidecar).unwrap();
    assert_eq!(ask(&[]), PaneStart::Held(VOICE.into()), "a supervised window's sidecar");
    // A handoff launch takes the lock next, which names or joins the holder: the pane leaves it to the lock.
    let locked = rs::pane_start(&h.restore, &h.state, "t1z", &h.socket, SUP, TTY, &h.cwd, &both(), &[VOICE.to_string()], true, &[], &WORLD);
    assert!(matches!(locked, PaneStart::Resume { .. }), "{locked:?}");
    assert_eq!(recovery::resume_conflict(true, false, true), Conflict::Report);
}

#[test]
fn a_reopen_that_meets_a_live_window_refuses_and_a_hand_typed_resume_drops_to_a_new_conversation() {
    assert_eq!(recovery::resume_conflict(false, true, false), Conflict::Proceed);
    assert_eq!(recovery::resume_conflict(true, true, false), Conflict::Refuse);
    assert_eq!(recovery::resume_conflict(true, false, false), Conflict::Fresh);
    assert_eq!(recovery::resume_conflict(true, true, true), Conflict::Report);
}

#[test]
fn a_reopen_goes_back_to_the_account_that_had_the_conversation_or_to_none() {
    let accounts: Vec<String> = ["a", "b", "c"].map(String::from).to_vec();
    assert_eq!(recovery::strict_account_choice(None, &accounts), AccountChoice::NotRequested);
    assert_eq!(recovery::strict_account_choice(Some("b"), &accounts), AccountChoice::Original(1));
    assert_eq!(recovery::strict_account_choice(Some("z"), &accounts), AccountChoice::Unavailable);
    assert_eq!(recovery::strict_account_refusal(Some("b"), "c").as_deref(), Some("the account b that had this conversation is not available, so it was not opened on another"));
    assert_eq!((recovery::strict_account_refusal(Some("b"), "b"), recovery::strict_account_refusal(None, "c")), (None, None));
}

#[test]
fn a_hangup_keeps_the_recovery_record_a_signal_keeps_the_pane_record_and_a_reopen_keeps_both() {
    let r = |signal, reopen| recovery::retire_on_end(signal, reopen);
    assert_eq!((r(0, false).recovery, r(0, false).restore), (true, true));
    assert_eq!((r(libc::SIGHUP, false).recovery, r(libc::SIGHUP, false).restore), (false, false));
    assert_eq!((r(libc::SIGTERM, false).recovery, r(libc::SIGTERM, false).restore), (true, false));
    assert_eq!((r(0, true).recovery, r(0, true).restore), (false, false));
}

fn argv(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| w.to_string()).collect()
}

/// All 64 launches of provider x handoff x flag x resume value, each with its expected stand written
/// out from the rule's own wording (a flag that writes nothing, no resume value, or a handoff Claude
/// launch with a full transcript id), not computed by `resumed`.
fn launches() -> Vec<(&'static str, bool, Vec<String>, Resumed)> {
    let mut all = vec![];
    for provider in ["claude", "codex"] {
        for handoff in [true, false] {
            for flag in [None, Some("-p"), Some("--print"), Some("--fork-session")] {
                for resume in [Some(("--resume", VOICE)), Some(("--resume", "not an id")), None, Some(("-r", VOICE))] {
                    let words: Vec<&str> = flag.into_iter().chain(resume.into_iter().flat_map(|(f, v)| [f, v])).collect();
                    let expected = match (flag, resume) {
                        (Some(_), _) | (_, None) => Resumed::NotWritten,
                        (None, Some((_, v))) if provider == "claude" && handoff && v == VOICE => Resumed::Locked(VOICE.into()),
                        (None, Some((_, v))) => Resumed::Unlocked(v.into()),
                    };
                    all.push((provider, handoff, argv(&words), expected));
                }
            }
        }
    }
    all
}

#[test]
fn the_resume_rule_stands_for_each_of_the_64_launches() {
    let all = launches();
    for (provider, handoff, args, expected) in &all {
        assert_eq!(&resume_claim::resumed(provider, *handoff, args), expected, "{provider} handoff={handoff} {args:?}");
    }
    let count = |f: fn(&Resumed) -> bool| all.iter().filter(|l| f(&l.3)).count();
    assert_eq!((count(|r| matches!(r, Resumed::Locked(_))), count(|r| matches!(r, Resumed::Unlocked(_))), count(|r| *r == Resumed::NotWritten), all.len()), (2, 10, 52, 64));
}

#[test]
fn only_a_supervised_claude_launch_with_a_full_id_takes_a_lock() {
    let all = launches();
    for (provider, handoff, args, _) in &all {
        let locks = *provider == "claude" && *handoff && !args.iter().any(|a| ["-p", "--print", "--fork-session", "not an id"].contains(&a.as_str())) && args.len() == 2;
        let got = resume_claim::lock_conversation(provider, *handoff, args);
        assert_eq!(got, locks.then(|| VOICE.to_string()), "{provider} handoff={handoff} {args:?}");
    }
    assert_eq!(all.iter().filter(|(p, h, a, _)| resume_claim::lock_conversation(p, *h, a).is_some()).count(), 2);
    assert_eq!(all.len(), 64);
}

#[test]
fn the_resume_rule_reads_the_options_only_and_the_first_resume_value() {
    let claude = |words: &[&str]| resume_claim::resumed("claude", true, &argv(words));
    assert_eq!(claude(&["--resume", VOICE, "--", "--fork-session"]), Resumed::Locked(VOICE.into()), "past `--` is the prompt");
    assert_eq!(claude(&["--", "--resume", VOICE]), Resumed::NotWritten, "and a resume there is a word of it");
    assert_eq!(claude(&["--resume"]), Resumed::NotWritten, "a dangling flag has no value");
    let (long, too_long) = ("a".repeat(128), "a".repeat(129));
    assert_eq!(claude(&["--resume", &long]), Resumed::Locked(long.clone()));
    assert_eq!(claude(&["--resume", &too_long]), Resumed::Unlocked(too_long.clone()));
    assert_eq!(claude(&["-r", VOICE, "--resume", OTHER]), Resumed::Locked(OTHER.into()), "--resume before -r");
    // The CLI keeps the LAST occurrence (commander 11.1.0, probed), whichever spelling it used.
    assert_eq!(claude(&["--resume", VOICE, "-r", OTHER]), Resumed::Locked(OTHER.into()));
    assert_eq!(claude(&[&format!("--resume={VOICE}"), "--resume", OTHER]), Resumed::Locked(OTHER.into()));
    assert_eq!(claude(&[&format!("--resume={VOICE}"), "-r", "--model", "sonnet"]), Resumed::NotWritten, "the last one is the picker");
    assert_eq!(claude(&["--name", &format!("--resume={VOICE}")]), Resumed::NotWritten, "another option's value");
}

/// jettoai/tally#30: a bare `--resume` opens Claude Code's picker and names no conversation, so the flag after it
/// (or the end of the args) is never read as an id and no lock is taken or looked for.
#[test]
fn a_bare_resume_names_no_conversation_whatever_follows_it() {
    for handoff in [true, false] {
        let r = |words: &[&str]| resume_claim::resumed("claude", handoff, &argv(words));
        for words in [
            &["--resume", "--name", "x"][..],
            &["-r", "--model", "sonnet"],
            &["--model", "sonnet", "--resume"],
            &["--resume", "--", "--resume", VOICE],
            &["--resume=", "--model", "sonnet"],
        ] {
            assert_eq!(r(words), Resumed::NotWritten, "handoff={handoff} {words:?}");
            assert_eq!(resume_claim::lock_conversation("claude", handoff, &argv(words)), None, "{words:?}");
        }
    }
    let claude = |words: &[&str]| resume_claim::resumed("claude", true, &argv(words));
    assert_eq!(claude(&["--resume", "--model", "sonnet", "-r", VOICE]), Resumed::Locked(VOICE.into()), "a bare flag beside a valued alias");
    assert_eq!(claude(&["--resume", VOICE, "--model", "x"]), Resumed::Locked(VOICE.into()));
    assert_eq!(claude(&[&format!("--resume={VOICE}")]), Resumed::Locked(VOICE.into()), "inline value");
    assert_eq!(resume_claim::resumed("claude", false, &argv(&["--resume=fix it"])), Resumed::Unlocked("fix it".into()));
    let bare = argv(&["--resume", "--model", "sonnet"]);
    assert!(!resume_claim::pane_checks_live(true, &bare, VOICE), "the injected id is the one the lock follows, not `--model`");
    assert!(resume_claim::pane_checks_live(false, &bare, VOICE));
}

#[test]
fn a_pane_looks_for_a_live_holder_only_when_its_launch_writes_the_conversation_and_takes_no_lock() {
    let checks = |handoff, words: &[&str], conversation| resume_claim::pane_checks_live(handoff, &argv(words), conversation);
    assert!(!checks(true, &[], VOICE), "the lock follows");
    assert!(checks(false, &[], VOICE));
    assert!(!checks(true, &["--fork-session"], VOICE));
    assert!(!checks(false, &["--fork-session"], VOICE), "a fork reads its parent and writes a new file");
    assert!(!checks(false, &["-p"], VOICE));
    assert!(checks(false, &["--", "--fork-session"], VOICE), "a prompt word is not a flag");
    assert!(!checks(true, &["--", "--fork-session"], VOICE));
    assert!(!checks(true, &["--resume", OTHER], VOICE), "the injected id comes last and the CLI keeps the last, so the lock follows it");
    assert!(checks(true, &[], "not an id"), "written, and no lock can be taken");
}

/// 35ceeb82 answered `Held` (exit 1) to `--no-handoff --fork-session` in a pane whose parent a live
/// window writes; the parent version resumed it.
#[test]
fn a_fork_of_a_pane_conversation_a_live_window_writes_resumes_it_whatever_the_supervision() {
    let h = home();
    let ask = |live: &[String], handoff, words: &[&str]| rs::pane_start(&h.restore, &h.state, "t1z", &h.socket, SUP, TTY, &h.cwd, &both(), live, handoff, &argv(words), &WORLD);
    let resumes = |p: &PaneStart| matches!(p, PaneStart::Resume { conversation, .. } if conversation == VOICE);
    let live = [VOICE.to_string()];
    assert!(resumes(&ask(&live, false, &["--fork-session"])), "a fork of a conversation another window writes");
    assert!(resumes(&ask(&live, true, &["--fork-session"])));
    assert_eq!(ask(&live, false, &["--", "--fork-session"]), PaneStart::Held(VOICE.into()), "a prompt word is not a fork");
    assert_eq!(ask(&live, false, &[]), PaneStart::Held(VOICE.into()), "a launch that writes it still finds the holder");
    assert!(resumes(&ask(&live, true, &[])), "left to the lock");
    let pid = std::process::id();
    let sidecar = format!(r#"{{"address":"t5","supervisorPid":{pid},"supervisorStart":"{}","conversationId":"{VOICE}"}}"#, start_text(pid).unwrap());
    std::fs::write(h.state.join(format!("{pid}.send-address-v1.json")), sidecar).unwrap();
    assert_eq!(ask(&[], false, &[]), PaneStart::Held(VOICE.into()), "control: the sidecar is seen");
    assert!(resumes(&ask(&[], false, &["--fork-session"])), "and a fork does not mind it");
}

#[test]
fn the_session_start_hook_settings_change_neither_the_lock_nor_the_fork_and_print_contracts() {
    use tally_terminal_host::claude_start::settings::{hook_command, inject, Injection};
    let words = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    for args in [
        words(&["--resume", VOICE]),
        words(&["-r", VOICE, "--model", "opus"]),
        words(&["--resume", VOICE, "--fork-session"]),
        words(&["--resume", VOICE, "--print", "hi"]),
        words(&["--continue"]),
        words(&["--resume"]),
        words(&["--model", "opus", "--", "--resume", OTHER]),
        words(&[]),
    ] {
        let Injection::Injected(spawned) = inject(&args, &hook_command("/x/tally")) else { panic!("{args:?} is injected") };
        assert_ne!(spawned, args, "the settings really are in the spawn arguments");
        for handoff in [true, false] {
            assert_eq!(resume_claim::resumed("claude", handoff, &spawned), resume_claim::resumed("claude", handoff, &args), "{args:?} handoff={handoff}");
            assert_eq!(resume_claim::lock_conversation("claude", handoff, &spawned), resume_claim::lock_conversation("claude", handoff, &args), "{args:?}");
        }
    }
    // and the lock still names the one writer of a named resume
    assert_eq!(resume_claim::lock_conversation("claude", true, &words(&["--resume", VOICE])), Some(VOICE.to_string()));
}
