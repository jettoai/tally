//! `tally send gemini --target <name> "<line>"`: one line typed into one idle Gemini window in a herdr
//! pane, and what that did, in the words and exit codes of the other sends.
//!
//! The judgement (is the window idle, what does the box show, is it submitted) is
//! `agent_census::gemini_screen::send`; this file is what is around it: the command line, which window
//! the name means, the one lock per window, and the text or `--json` that comes out.
//!
//! WHICH WINDOW. `--target` is the name `tally session list --all` prints under `external[]`,
//! `<checkout>/gemini`, matched exactly and with its case. Two windows with one name is ambiguity
//! (exit 8, both directories listed) even when only one of them could be typed into. Nothing else
//! names a window here: no address, no `--project`, no `--session`.
//!
//! WHAT IT DOES NOT DO: wait for the answer (`--wait`), change the model, interrupt, or read history.
//! `--json` says `receipt: unconfirmed` and `completion: not_requested` even when the line was
//! submitted: the screen emptying is not Gemini taking the turn.

use crate::label;
use crate::result::{self, CandidateInfo, ErrorInfo, ErrorKind, Receipt, TargetInfo, Written};
use crate::wait_run::{take_slot, Take};
use crate::permit::WriteState;
use std::path::Path;
use tally_agent_census::catalog::{Kind, Provider};
use tally_agent_census::gemini_screen::compose::check_line;
use tally_agent_census::gemini_screen::gate::Refusal;
use tally_agent_census::gemini_screen::send::{self, End, Outcome, Typed};
use tally_agent_census::Agent;

pub const USAGE: &str = "usage: tally send gemini --target <checkout>/gemini [--json] [--] <one line>

Types one line into an idle Gemini window in a herdr pane and presses Return, after the screen has
shown that the window is idle with an empty input box and that the box holds exactly the line. It
says how much was typed and whether the screen shows the line submitted; that is not a receipt from
Gemini. <checkout>/gemini is the name `tally session list --all` prints for it. One plain line of at
most 200 bytes: no line break, no control character, no leading `!` (Gemini would run it as a shell
command), no leading, trailing or doubled space. Waiting for the answer, changing the model,
interrupting and reading history are not available for Gemini.";

#[derive(Debug, PartialEq, Eq)]
pub struct Line {
    pub target: String,
    pub text: String,
    pub json: bool,
}

/// Flags the other sends have and this one does not, named so the refusal can say so.
const UNAVAILABLE: [&str; 8] = ["--wait", "--timeout", "--result-text", "--no-queue", "--composer-only", "--session", "--project", "--provider"];

/// The line after `gemini`, or why not (`json` says how a refusal is printed).
pub fn parse(args: &[String]) -> Result<Line, (String, bool)> {
    let json_seen = args.iter().take_while(|a| *a != "--").any(|a| a == "--json");
    let (mut target, mut json, mut word, mut literal, mut problem, mut i) = (None::<String>, false, None::<String>, false, None::<String>, 0);
    while i < args.len() {
        let w = args[i].as_str();
        i += 1;
        if !literal && w == "--" {
            literal = true;
        } else if !literal && w == "--target" {
            match args.get(i) {
                Some(v) if target.is_none() && !v.is_empty() && !v.starts_with('-') => target = Some(v.clone()),
                _ => problem = problem.or_else(|| Some("--target takes one name, once".into())),
            }
            i += 1;
        } else if !literal && w == "--json" && !json {
            json = true;
        } else if !literal && UNAVAILABLE.contains(&w) {
            problem = problem.or_else(|| Some(format!("{w} is not available for Gemini: this sends one line and does not wait for the answer")));
        } else if !literal && w.starts_with('-') {
            problem = problem.or_else(|| Some(format!("unknown option {w}")));
        } else if word.is_some() {
            problem = problem.or_else(|| Some("more than one line given: quote the line as one argument".into()));
        } else {
            word = Some(w.to_string());
        }
    }
    match (problem, target, word) {
        (None, Some(target), Some(text)) => Ok(Line { target, text, json }),
        (Some(p), ..) => Err((p, json_seen)),
        (None, None, _) => Err(("--target <checkout>/gemini is required".into(), json_seen)),
        (None, _, None) => Err(("the line to type is missing".into(), json_seen)),
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct Rendered {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

fn target_info(name: Option<&str>) -> Option<TargetInfo> {
    let target = TargetInfo::local(None, Some("gemini".into()), None);
    Some(match name {
        Some(n) => target.listed(n.into(), false),
        None => target,
    })
}

fn kind_of(reason: &str) -> ErrorKind {
    match reason {
        "empty" | "too_long" | "control_character" | "bang_prefix" | "odd_spacing" => ErrorKind::Usage,
        "blocked" => ErrorKind::DialogOpen,
        "working" | "draft" | "shell_mode" | "no_hint" | "no_composer" | "unreadable" => ErrorKind::TargetBusy,
        "not_herdr_gemini" | "version_unknown" | "version_unsupported" => ErrorKind::UnsupportedTransport,
        _ => ErrorKind::TargetUnavailable,
    }
}

fn refused(kind: ErrorKind, message: String, name: Option<&str>, candidates: Vec<CandidateInfo>, json: bool) -> Rendered {
    if json {
        let doc = result::refused(kind, message, "herdr_tui", candidates, target_info(name));
        return Rendered { exit_code: kind.exit_code(), stdout: format!("{}\n", doc.to_json()), stderr: String::new() };
    }
    Rendered { exit_code: kind.exit_code(), stdout: String::new(), stderr: format!("{message}\n") }
}

/// The ending of a send that reached the window.
pub fn render(name: &str, o: &Outcome, json: bool) -> Rendered {
    if o.nothing_typed() {
        return refused(kind_of(o.reason), o.sentence(), Some(name), vec![], json);
    }
    let sentence = o.sentence();
    let (written, state) = match (o.typed, o.end) {
        (Typed::Whole, End::Submitted) => (Written::Known(WriteState::Whole), "submitted"),
        (Typed::Whole, End::NotSubmitted) => (Written::Known(WriteState::Whole), "not_submitted"),
        (Typed::Whole, End::Unconfirmed) => (Written::Known(WriteState::Whole), "unconfirmed"),
        (Typed::Partial(_), _) => (Written::Known(WriteState::Partial), "not_submitted"),
        _ => (Written::Unknown, "unconfirmed"),
    };
    let ok = o.end == End::Submitted;
    let error = (!ok).then(|| ErrorInfo { kind: ErrorKind::TargetUnavailable.as_str(), message: sentence.clone(), candidates: vec![] });
    if json {
        let doc = result::after_write(target_info(Some(name)), "herdr_tui", state, written, Receipt { state: "unconfirmed", evidence: None }, error);
        return Rendered { exit_code: i32::from(!ok), stdout: format!("{}\n", doc.to_json()), stderr: String::new() };
    }
    if ok {
        Rendered { exit_code: 0, stdout: format!("{name}: {sentence}\n"), stderr: String::new() }
    } else {
        Rendered { exit_code: 1, stdout: String::new(), stderr: format!("{name}: {sentence}\n") }
    }
}

fn name_of(a: &Agent) -> String {
    format!("{}/{}", a.directory.as_deref().and_then(label::checkout_name).unwrap_or("?"), a.provider.name())
}

/// `args` is what follows `gemini`. `agents` is the census (no screens read), `supervised` the pids a
/// Tally supervisor holds (never listed under `external[]`), `state_dir` where the per-window lock lives.
pub fn run(args: &[String], agents: &[Agent], supervised: &[u32], state_dir: &Path, env: &send::Env) -> Rendered {
    let line = match parse(args) {
        Ok(l) => l,
        Err((problem, json)) => return refused(ErrorKind::Usage, format!("{problem}\n\n{USAGE}"), None, vec![], json),
    };
    let shown = |a: &&Agent| a.launcher.name() != "tally" && !supervised.contains(&a.pid);
    let named: Vec<&Agent> = agents.iter().filter(shown).filter(|a| a.provider == Provider::Gemini && name_of(a) == line.target).collect();
    let json = line.json;
    let candidates = |v: &[&Agent]| -> Vec<CandidateInfo> {
        v.iter().map(|a| CandidateInfo { address: None, provider: Some("gemini".into()), directory: a.directory.clone(), state: None, supervisor_pid: None }).collect()
    };
    let agent = match named.as_slice() {
        [] => {
            let msg = format!("no Gemini window is named {}: `tally session list --all` shows the names (only Gemini windows in a herdr pane can be typed into)", line.target);
            return refused(ErrorKind::NotFound, msg, None, vec![], json);
        }
        [one] => *one,
        many => {
            let dirs: Vec<String> = many.iter().map(|a| format!("  {} (pid {})", a.directory.as_deref().unwrap_or("?"), a.pid)).collect();
            let msg = format!("{} names {} Gemini windows; none was typed into:\n{}", line.target, many.len(), dirs.join("\n"));
            return refused(ErrorKind::AmbiguousTarget, msg, None, candidates(many), json);
        }
    };
    if agent.kind != Kind::Interactive || agent.terminal_host != "herdr_tui" {
        let msg = format!("{} runs in {} and not in a herdr pane: only a Gemini in a herdr pane can be typed into", line.target, agent.terminal_host);
        return refused(ErrorKind::UnsupportedTransport, msg, Some(&line.target), vec![], json);
    }
    // Content first: a line that cannot be typed is a usage error whatever the window looks like.
    if let Err(code) = check_line(&line.text) {
        let msg = Refusal(code).sentence().to_string();
        return refused(ErrorKind::Usage, msg, Some(&line.target), vec![], json);
    }
    let key = format!("gemini-{}-{}", agent.pid, agent.process_start_us);
    let _slot = match take_slot(state_dir, &key) {
        Take::Held(slot) => slot,
        Take::Busy => return refused(ErrorKind::TargetBusy, "another send is typing into this Gemini window right now; nothing was typed".into(), Some(&line.target), vec![], json),
        Take::Failed => return refused(ErrorKind::TargetUnavailable, "the lock that lets one send at a time into this window could not be taken; nothing was typed".into(), Some(&line.target), vec![], json),
    };
    render(&line.target, &send::run(env, agent, &line.text), json)
}
