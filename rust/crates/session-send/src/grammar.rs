//! The command line of the verbs that name one window: `tally type|send <provider>`, `session send`,
//! `message <provider>` and `session model`. Which word is a flag, which cannot go together, what is
//! content. One scan, so the `--target` sentence is found by the same pass that refuses the line.
//!
//! `--` ends the flags; at most one bare word is content; a dash word before `--` that no table lists
//! is a usage error; a flag given twice is too. `session model` takes `--effort`, `--wait` and `--json`
//! out of the whole line first, `--` included (its long-standing reading), then scans what is left.
use crate::refusal::target_problem;
use crate::result::Refusal;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
    /// `tally session send`: no provider word.
    Session,
    /// `tally type|send <provider>`: the provider is the first word, then `Session`'s grammar.
    Provider,
    /// `tally message <provider>`.
    Message,
    /// `tally session model`.
    Model,
}

pub const PROVIDERS: [&str; 2] = ["claude", "codex"];
/// What `--wait` waits when `--timeout` does not say.
pub const DEFAULT_WAIT_SECS: u32 = 180;

/// (flag, takes a value). The four that say WHICH window come with every verb.
const ADDRESS: [(&str, bool); 4] = [("--session", true), ("--project", true), ("--provider", true), ("--target", true)];
const SEND: [(&str, bool); 6] =
    [("--wait", false), ("--result-text", false), ("--timeout", true), ("--json", false), ("--no-queue", false), ("--composer-only", false)];
const MESSAGE: [(&str, bool); 3] = [("--json", false), ("--dry-run", false), ("--file", true)];

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Parsed {
    /// The provider word of `Provider` and `Message`.
    pub lead: Option<String>,
    /// The one bare word: the text, the message, the model.
    pub word: Option<String>,
    pub session: Option<String>,
    pub project: Option<String>,
    pub provider: Option<String>,
    pub target: Option<String>,
    pub file: Option<String>,
    pub effort: Option<String>,
    /// How long the verb waits: `--wait` (`--timeout`, else the default) for a send, its seconds for a model pick.
    pub wait_secs: Option<u32>,
    pub json: bool,
    pub no_queue: bool,
    pub composer_only: bool,
    pub result_text: bool,
    pub dry_run: bool,
}

/// Why a line was refused: the `--target` value that is the cause when one is (its own sentence beats
/// the whole usage text), and whether `--json` stood before `--`, which says how the refusal is printed.
#[derive(Debug)]
pub struct Fault {
    pub target_problem: Option<Refusal>,
    pub json: bool,
}

struct Scan {
    flags: Vec<(&'static str, Option<String>)>,
    word: Option<String>,
    problem: Option<Refusal>,
    fault: bool,
}

fn value_ok(flag: &str, value: Option<&str>) -> bool {
    match (flag, value) {
        // An empty directory is every reading of it a guess, so it is refused.
        ("--project", Some(v)) => !v.is_empty(),
        ("--provider", Some(v)) => PROVIDERS.contains(&v),
        ("--target", Some(v)) => target_problem(v).is_none(),
        ("--timeout", Some(v)) => v.parse::<i64>().is_ok_and(|n| (1..=900).contains(&n)),
        _ => true,
    }
}

/// Keeps scanning after a fault (a valued flag still takes its value) so a later bad `--target`
/// is still named; the verdict is `fault`.
fn scan(table: &[(&'static str, bool)], args: &[String]) -> Scan {
    let mut s = Scan { flags: vec![], word: None, problem: None, fault: false };
    let (mut literal, mut i) = (false, 0);
    while i < args.len() {
        let w = args[i].as_str();
        i += 1;
        if !literal {
            if w == "--" {
                literal = true;
                continue;
            }
            if let Some(&(name, valued)) = table.iter().chain(&ADDRESS).find(|(n, _)| *n == w) {
                let value = if valued { args.get(i).cloned() } else { None };
                i += usize::from(value.is_some());
                if name == "--target" && s.problem.is_none() {
                    s.problem = value.as_deref().and_then(target_problem);
                }
                s.fault |= (valued && value.is_none()) || s.flags.iter().any(|(n, _)| *n == name) || !value_ok(name, value.as_deref());
                s.flags.push((name, value));
                continue;
            }
            if w.starts_with('-') {
                s.fault = true;
                continue;
            }
        }
        if s.word.is_some() {
            s.fault = true;
        } else {
            s.word = Some(w.to_string());
        }
    }
    s
}

/// `--effort <v>`, `--wait <1..60>` and `--json`, each once, taken out of the whole line; the rest.
fn model_prelude(args: &[String]) -> Option<(Vec<String>, Option<String>, Option<u32>, bool)> {
    let (mut rest, mut effort, mut wait, mut json, mut i) = (vec![], None, None, false, 0);
    while i < args.len() {
        match args[i].as_str() {
            "--effort" if effort.is_none() && i + 1 < args.len() => effort = Some(args[i + 1].clone()),
            "--wait" if wait.is_none() && i + 1 < args.len() => wait = Some(args[i + 1].parse::<u32>().ok().filter(|n| (1..=60).contains(n))?),
            "--json" if !json => {
                json = true;
                i += 1;
                continue;
            }
            "--effort" | "--wait" | "--json" => return None,
            other => {
                rest.push(other.to_string());
                i += 1;
                continue;
            }
        }
        i += 2;
    }
    Some((rest, effort, wait, json))
}

/// Whether `--json` stood before `--`, which says how a refusal is printed.
fn json_before_end(args: &[String]) -> bool {
    args.iter().take_while(|a| *a != "--").any(|a| a == "--json")
}

pub fn parse(verb: Verb, args: &[String]) -> Result<Parsed, Fault> {
    let refuse = |problem| Fault { target_problem: problem, json: json_before_end(args) };
    let needs_lead = matches!(verb, Verb::Provider | Verb::Message);
    let lead = args.first().filter(|a| PROVIDERS.contains(&a.as_str())).filter(|_| needs_lead);
    let (mut p, mut ok) = (Parsed { lead: lead.cloned(), ..Parsed::default() }, !needs_lead || lead.is_some());
    let owned;
    let body: &[String] = if verb == Verb::Model {
        let Some((rest, effort, wait, json)) = model_prelude(args) else { return Err(refuse(None)) };
        (p.effort, p.wait_secs, p.json, owned) = (effort, wait, json, rest);
        &owned
    } else if lead.is_some() {
        &args[1..]
    } else {
        args
    };
    let table: &[(&'static str, bool)] = match verb {
        Verb::Session | Verb::Provider => &SEND,
        Verb::Message => &MESSAGE,
        Verb::Model => &[],
    };
    let s = scan(table, body);
    let has = |n: &str| s.flags.iter().any(|(f, _)| *f == n);
    let val = |n: &str| s.flags.iter().find(|(f, _)| *f == n).and_then(|(_, v)| v.clone());
    (p.session, p.project, p.provider, p.target) = (val("--session"), val("--project"), val("--provider"), val("--target"));
    // Two addresses are not an address, and `--provider` only narrows a `--project`.
    ok &= !s.fault && [&p.session, &p.project, &p.target].iter().filter(|x| x.is_some()).count() <= 1;
    ok &= p.provider.is_none() || p.project.is_some();
    match verb {
        Verb::Session | Verb::Provider => {
            let (wait, timeout) = (has("--wait"), val("--timeout"));
            // `--timeout` and `--result-text` mean nothing without `--wait`, which withdraws on its own deadline.
            ok &= (wait || (timeout.is_none() && !has("--result-text"))) && !(wait && has("--no-queue"));
            p.wait_secs = wait.then(|| timeout.and_then(|t| t.parse().ok()).unwrap_or(DEFAULT_WAIT_SECS));
            (p.json, p.no_queue, p.composer_only, p.result_text) = (has("--json"), has("--no-queue"), has("--composer-only"), has("--result-text"));
        }
        Verb::Message => (p.json, p.dry_run, p.file) = (has("--json"), has("--dry-run"), val("--file")),
        // `--target` is refused rather than dropped: the pick would go into the window it runs in.
        Verb::Model => ok &= p.target.is_none() && s.word.is_some(),
    }
    // The position already answered which provider, so a second answer is a repeat or a contradiction.
    ok &= !needs_lead || p.provider.is_none();
    p.word = s.word;
    if ok { Ok(p) } else { Err(refuse(s.problem)) }
}

/// Why `args` is not a request of `verb`, for a line `parse` refused (or one the caller refused after it).
pub fn fault(verb: Verb, args: &[String]) -> Fault {
    parse(verb, args).err().unwrap_or_else(|| Fault { target_problem: None, json: json_before_end(args) })
}

/// How `--project <typed>` is spelled: a path (a `/`, a leading `~` or a leading `.`) or a bare project
/// name. The spelling alone decides, never the disk: `--project tally` must mean the same session
/// wherever the command line is run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectKind {
    Path,
    Name,
}

pub fn project_kind(typed: &str) -> ProjectKind {
    if typed.contains('/') || typed.starts_with('~') || typed.starts_with('.') {
        ProjectKind::Path
    } else {
        ProjectKind::Name
    }
}

/// Which grammar a `tally message <provider> ...` line is written in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    /// The first word is no provider: usage.
    Usage,
    /// `--socket`, `--home` or `--thread` is written out: the native address by hand.
    Explicit,
    /// A Claude window named by pid, directory, address or by being run inside it.
    Addressed,
    /// A Codex window named that way: its home and thread are looked up (`codex_route`), as a Claude window's socket is.
    AddressedCodex,
}

/// Decided on the raw words alone, before any roster is read. `--session` is no explicit key (a pid in
/// one grammar, a UUID in the other). The scan stops at `--`: what follows is the message, so
/// `claude -- --socket` sends those words and is not an address.
pub fn message_route(args: &[String]) -> Route {
    let Some(provider) = args.first().filter(|a| PROVIDERS.contains(&a.as_str())) else { return Route::Usage };
    let explicit = args[1..].iter().take_while(|w| *w != "--").any(|w| ["--socket", "--home", "--thread"].contains(&w.as_str()));
    match (explicit, provider.as_str()) {
        (true, _) => Route::Explicit,
        (false, "claude") => Route::Addressed,
        (false, _) => Route::AddressedCodex,
    }
}
