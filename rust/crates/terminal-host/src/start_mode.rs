//! The one reading of a Claude launch's start mode: which conversation (if any) the arguments pick
//! up, and what a relaunch of them must carry. Launch, relaunch and the one-writer lock
//! (`resume_claim`) all read arguments through here; the Swift side only calls it.
//!
//! The words are Claude Code's own commander registrations (read out of the CLI binary, 2.1.223):
//! `--resume [value]` takes the next word only when it is not itself a flag, `--continue` takes none,
//! and a bare `--` ends the options (past it is the prompt). A bare `--resume` opens the picker and
//! names nothing, so `--resume --model sonnet` resumes no one and `--model sonnet` stays a pair.
//!
//! Identity evidence is not decided here: a start mode only says what the user ASKED for. Nothing in
//! this file reads a file time, so no mtime can become a writable key.

/// How many words a flag takes with it.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Arity {
    Zero,
    One,
    /// `[value]`: the next word only when it is not a flag (`--resume`: bare opens the picker).
    Optional,
    /// `<values...>`: every following word up to the next flag.
    Variadic,
}

pub const PRINT_FLAGS: [&str; 2] = ["--print", "-p"];
pub const CONTINUE_FLAGS: [&str; 2] = ["--continue", "-c"];
pub const OPTIONAL_VALUE_FLAGS: [&str; 2] = ["--resume", "-r"];

/// Options that consume no word, besides the print and continue flags.
const ZERO_VALUE_FLAGS: &[&str] = &[
    "--verbose", "--bare", "--safe-mode", "--init", "--init-only", "--maintenance",
    "--include-hook-events", "--include-partial-messages", "--forward-subagent-text",
    "--session-mirror", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions",
    "--replay-user-messages", "--enable-auth-status", "--exclude-dynamic-system-prompt-sections",
    "--fork-session", "--deep-link-origin", "--no-session-persistence", "--reply-on-resume",
    "--ide", "--strict-mcp-config", "--disable-slash-commands", "--chrome", "--no-chrome",
    "--tmux", "--enable-auto-mode", "--bg", "--background", "--brief", "--ax-screen-reader",
    "--plan-mode-required", "--help", "-h", "--version", "-v", "--debug-to-stderr", "-d2e",
];

/// Options that consume every following word until the next flag. Read as taking one value, they
/// would throw arguments away (`--add-dir one two` would lose `two`).
pub const VARIADIC_FLAGS: [&str; 11] = [
    "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools", "--tools",
    "--mcp-config", "--betas", "--add-dir", "--channels",
    "--dangerously-load-development-channels", "--file",
];

/// The flags that take no word, as a list (the print and continue flags included).
pub fn zero_value_flags() -> Vec<&'static str> {
    PRINT_FLAGS.iter().chain(&CONTINUE_FLAGS).chain(ZERO_VALUE_FLAGS.iter()).copied().collect()
}

/// How many words this flag takes. A `--flag=value` token carries its own value. Anything unlisted
/// is assumed to take one: the opposite guess would delete an argument the launch was given.
pub fn arity(flag: &str) -> Arity {
    let listed_zero = PRINT_FLAGS.contains(&flag) || CONTINUE_FLAGS.contains(&flag) || ZERO_VALUE_FLAGS.contains(&flag);
    if (flag.starts_with("--") && flag.contains('=')) || listed_zero {
        Arity::Zero
    } else if OPTIONAL_VALUE_FLAGS.contains(&flag) {
        Arity::Optional
    } else if VARIADIC_FLAGS.contains(&flag) {
        Arity::Variadic
    } else {
        Arity::One
    }
}

/// The part of an argument vector that is still options: everything before the first bare `--`.
pub fn options_only(args: &[String]) -> &[String] {
    &args[..args.iter().position(|a| a == "--").unwrap_or(args.len())]
}

fn is_flag(word: &str) -> bool {
    word.starts_with('-')
}

/// Options whose value is REQUIRED (commander `<value>`): the next word is theirs whatever it looks
/// like, so `--name --resume=B` names a session `--resume=B` and resumes nothing. The main CLI's
/// own registrations, read out of the 2.1.347 binary (`grep -a` over the `--flag <value>` strings,
/// then cut to the options the interactive CLI takes). A flag missing here is read as taking no
/// word, the direction that can only find MORE resume selectors, never fewer.
const REQUIRED_VALUE_FLAGS: &[&str] = &[
    "--agent", "--agents", "--append-system-prompt", "--debug-file", "--effort", "--fallback-model",
    "--input-format", "--json-schema", "--max-budget-usd", "--max-thinking-tokens", "--max-turns",
    "--model", "--name", "-n", "--output-format", "--permission-mode", "--permission-prompt-tool",
    "--plugin-dir", "--session-id", "--setting-sources", "--settings", "--system-prompt", "--thinking",
];

/// Options whose value is optional like `--resume`'s (commander `[value]`): the next word only when
/// it is not a flag.
const OPTIONAL_OTHER_FLAGS: &[&str] = &["-d", "--debug", "-w", "--worktree", "--from-pr", "--remote-control", "--rc"];

/// What one `--resume` / `-r` said.
#[derive(Debug, PartialEq, Eq, Clone)]
pub enum Pick {
    /// A value: the next word (not a flag) or the part after `--resume=`.
    Value(String),
    /// No value: the picker.
    Bare,
    /// `--resume=` with nothing after it: neither a value nor the picker.
    Empty,
}

/// The start flags of an options vector, found the way the CLI's parser finds them: a word that is
/// the value of another option is not a start flag, and a flag that takes a required value takes the
/// next word whatever it looks like.
struct Walk {
    /// Every `--resume` / `-r` occurrence: the words it covers (flag and value) and what it said.
    picks: Vec<(std::ops::Range<usize>, Pick)>,
    /// Whether `--print` / `-p` and `--fork-session` stand where a flag stands (not as another option's value).
    print: bool,
    fork: bool,
    /// The position of every `--continue` / `-c`.
    continues: Vec<usize>,
    /// Every `--settings <v>` / `--settings=<v>` standing where a flag stands.
    settings: Vec<SettingsFlag>,
}

/// One `--settings` occurrence: the words it covers and the value it carries.
#[derive(Debug, PartialEq, Eq, Clone)]
pub struct SettingsFlag {
    pub range: std::ops::Range<usize>,
    /// None when `--settings` is the last word and has no value.
    pub value: Option<String>,
    /// Spelled `--settings=<value>`.
    pub joined: bool,
}

/// The `--settings` flags of `args`, read the way every other start flag is (a word that is another
/// option's value, or sits past a bare `--`, is not one).
pub fn settings_flags(args: &[String]) -> Vec<SettingsFlag> {
    walk(options_only(args)).settings
}

fn walk(options: &[String]) -> Walk {
    let mut found = Walk { picks: Vec::new(), continues: Vec::new(), print: false, fork: false, settings: Vec::new() };
    let mut i = 0;
    while i < options.len() {
        let a = options[i].as_str();
        let next_word = options.get(i + 1).filter(|v| !is_flag(v));
        let taken = if let Some(v) = a.strip_prefix("--resume=") {
            found.picks.push((i..i + 1, if v.is_empty() { Pick::Empty } else { Pick::Value(v.to_string()) }));
            0
        } else if OPTIONAL_VALUE_FLAGS.contains(&a) {
            match next_word {
                Some(v) => found.picks.push((i..i + 2, Pick::Value(v.clone()))),
                None => found.picks.push((i..i + 1, Pick::Bare)),
            }
            usize::from(next_word.is_some())
        } else if PRINT_FLAGS.contains(&a) {
            found.print = true;
            0
        } else if a == "--fork-session" {
            found.fork = true;
            0
        } else if CONTINUE_FLAGS.contains(&a) {
            found.continues.push(i);
            0
        } else if let Some(v) = a.strip_prefix("--settings=") {
            found.settings.push(SettingsFlag { range: i..i + 1, value: Some(v.to_string()), joined: true });
            0
        } else if a == "--settings" {
            let value = options.get(i + 1).cloned();
            found.settings.push(SettingsFlag { range: i..i + 1 + usize::from(value.is_some()), value, joined: false });
            usize::from(i + 1 < options.len())
        } else if REQUIRED_VALUE_FLAGS.contains(&a) {
            usize::from(i + 1 < options.len())
        } else if VARIADIC_FLAGS.contains(&a) {
            let rest = options[i + 1..].iter().skip(1).take_while(|v| !is_flag(v)).count();
            usize::from(i + 1 < options.len()) + rest
        } else if OPTIONAL_OTHER_FLAGS.contains(&a) {
            usize::from(next_word.is_some())
        } else {
            0
        };
        i += 1 + taken;
    }
    found
}

/// What the options say about `--resume` / `-r`, read one way for every caller (jettoai/tally#30).
/// The CLI keeps the LAST occurrence of an option (commander 11.1.0, probed), so the one that counts
/// is the last, whichever spelling it used.
#[derive(Debug, PartialEq, Eq, Default, Clone)]
pub struct Selectors {
    /// Every value, in the order typed (`tally resume` refuses more than one name).
    pub values: Vec<String>,
    /// The last occurrence was a bare `--resume` / `-r`: the picker.
    pub bare: bool,
    /// The value the last occurrence carried, which is the conversation named.
    pub chosen: Option<String>,
    /// Any `--resume` / `-r` at all (a value, a bare one, or an empty `--resume=`).
    pub picked: bool,
    /// `--print` / `-p`, `--fork-session` and `--continue` / `-c` standing where a flag stands (a word
    /// that is another option's value, or sits past a bare `--`, is not one). The one place launch,
    /// relaunch and the one-writer lock ask.
    pub print: bool,
    pub fork: bool,
    pub continues: bool,
}

pub fn selectors(args: &[String]) -> Selectors {
    let w = walk(options_only(args));
    let values = w.picks.iter().filter_map(|(_, p)| if let Pick::Value(v) = p { Some(v.clone()) } else { None }).collect();
    let (bare, chosen) = match w.picks.last().map(|(_, p)| p) {
        Some(Pick::Value(v)) => (false, Some(v.clone())),
        Some(Pick::Bare) => (true, None),
        _ => (false, None),
    };
    Selectors { values, bare, chosen, picked: !w.picks.is_empty(), print: w.print, fork: w.fork, continues: !w.continues.is_empty() }
}

/// The picker opens: the last `--resume` / `-r` has no value. The only start mode whose conversation
/// is chosen LATER, by a person.
pub fn opens_picker(args: &[String]) -> bool {
    selectors(args).bare
}

/// `options` without every `--resume` / `-r` (and its value) and every `--continue` / `-c`.
fn without_start_flags(options: &[String]) -> Vec<String> {
    let w = walk(options);
    options
        .iter()
        .enumerate()
        .filter(|(i, _)| !w.continues.contains(i) && !w.picks.iter().any(|(r, _)| r.contains(i)))
        .map(|(_, a)| a.clone())
        .collect()
}

/// Same shape as `isTranscriptSessionID` (TranscriptSignals.swift): a plain id of at most 128.
pub fn is_transcript_id(id: &str) -> bool {
    !id.is_empty() && id.chars().count() <= 128 && id.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_')
}

/// A full session id as Claude Code writes it: `8-4-4-4-12` hex digits. `daily` passes
/// `is_transcript_id` (it is only a safe file name) and is a NAME; naming a conversation by name
/// writes `<uuid>.jsonl`, so `daily.jsonl` never appears.
pub fn is_session_uuid(id: &str) -> bool {
    let groups: Vec<&str> = id.split('-').collect();
    groups.len() == 5
        && groups.iter().zip([8, 4, 4, 4, 12]).all(|(g, n)| g.len() == n && g.bytes().all(|b| b.is_ascii_hexdigit()))
}

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum StartMode {
    /// No start flag: a new conversation.
    Fresh,
    /// A bare `--resume`: the picker opens and a person chooses later.
    Picker,
    /// `--resume <uuid>`: one conversation, by its full session id.
    ById(String),
    /// `--continue` / `-c`: the newest one the home knows.
    Continue,
    /// `--resume <words>`: a name or a search term, not an id (`--resume daily`).
    Search(String),
    /// A resume or continue with `--fork-session`: reads its parent, writes a new file.
    Fork,
    /// `--print` / `-p`: a one-shot run, no conversation to keep.
    Print,
}

/// The start mode the options ask for. Print wins over everything and a fork over its source. The
/// rest follow the order a relaunch has always used: the picker, then `--continue`, then a value.
pub fn start_mode(args: &[String]) -> StartMode {
    let s = selectors(args);
    if s.print {
        StartMode::Print
    } else if s.fork && (s.continues || s.bare || s.chosen.is_some()) {
        StartMode::Fork
    } else if s.bare {
        StartMode::Picker
    } else if s.continues {
        StartMode::Continue
    } else if let Some(v) = s.chosen {
        if is_session_uuid(&v) { StartMode::ById(v) } else { StartMode::Search(v) }
    } else {
        StartMode::Fresh
    }
}

/// `args` before any bare `--` split into the options (with their values) and the positional words,
/// each in typed order. The tail past `--` is in neither.
pub fn split_positionals(args: &[String]) -> (Vec<String>, Vec<String>) {
    let options = options_only(args);
    let (mut kept, mut positionals, mut i) = (Vec::new(), Vec::new(), 0);
    while i < options.len() {
        let token = &options[i];
        i += 1;
        // A bare "-" is stdin, and anything not starting with a dash is the prompt.
        if !is_flag(token) || token == "-" {
            positionals.push(token.clone());
            continue;
        }
        kept.push(token.clone());
        let arity = arity(token);
        if arity == Arity::Zero {
            continue;
        }
        while i < options.len() && !is_flag(&options[i]) {
            kept.push(options[i].clone());
            i += 1;
            if arity != Arity::Variadic {
                break;
            }
        }
    }
    (kept, positionals)
}

/// `args` with every positional removed (the session's initial prompt), keeping options and values.
/// The tail past a bare `--` goes too, marker included.
pub fn without_positionals(args: &[String]) -> Vec<String> {
    split_positionals(args).0
}

/// `args` minus the given value-taking flags and their values; the tail from a bare `--` on is
/// passed through untouched. An optional-value flag takes the next word only when it is not a flag.
pub fn removing_flag_pairs(args: &[String], flags: &[String]) -> Vec<String> {
    let options = options_only(args);
    let (mut out, mut skip) = (Vec::new(), false);
    for (i, a) in options.iter().enumerate() {
        if skip {
            skip = false;
            continue;
        }
        if flags.contains(a) {
            let next = options.get(i + 1);
            skip = arity(a) != Arity::Optional || next.is_some_and(|n| !is_flag(n));
            continue;
        }
        out.push(a.clone());
    }
    out.extend_from_slice(&args[options.len()..]);
    out
}

/// `args` without a hand-typed `--continue` / `-c` / `--resume <id>` / `-r <id>`, options only. A
/// word that is another option's value is not one (`--name --resume=B` keeps both words).
pub fn removing_hand_typed_session(args: &[String]) -> Vec<String> {
    let options = options_only(args);
    let mut kept = without_start_flags(options);
    kept.extend_from_slice(&args[options.len()..]);
    kept
}

/// `--resume <value>`, or `--resume=<value>` when the value starts with a dash: apart from the flag
/// such a value would be read as another option (`--resume=-- first failed deploy` is a search term).
fn resume_pair(value: &str) -> Vec<String> {
    if value.starts_with('-') { vec![format!("--resume={value}")] } else { vec!["--resume".into(), value.into()] }
}

/// The launch args a relaunch runs with. A known session id resumes that conversation. With none, a
/// move to ANOTHER account drops the start flags (they would name a different conversation there),
/// while a relaunch on the SAME account keeps the start mode the launch was given. A picker nobody
/// has chosen from stays a bare `--resume` on either account unless `fresh` (an explicit empty
/// window) asked otherwise. Every relaunch loses the positionals: the resumed conversation already
/// holds the initial prompt.
pub fn relaunch_args(args: &[String], session_id: Option<&str>, same_account: bool, fork: bool, fresh: bool) -> Vec<String> {
    let options = without_positionals(args);
    let asked = selectors(&options);
    let next = without_start_flags(&options);
    let unforked: Vec<String> = next.iter().filter(|a| *a != "--fork-session").cloned().collect();
    let with = |head: Vec<String>, tail: &[String]| head.into_iter().chain(tail.iter().cloned()).collect::<Vec<_>>();
    if let Some(id) = session_id {
        let mut head = resume_pair(id);
        if fork {
            head.push("--fork-session".to_string());
        }
        return with(head, &unforked);
    }
    if !fresh && asked.bare {
        return with(vec!["--resume".into()], &next);
    }
    if !same_account {
        return unforked;
    }
    if asked.continues {
        return with(vec!["--continue".into()], &next);
    }
    match asked.chosen {
        Some(asked) => with(resume_pair(&asked), &next),
        None => next,
    }
}
