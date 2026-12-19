//! UniFFI surface of a launch's start mode (rust/crates/terminal-host `start_mode`): which conversation
//! the arguments pick up and what a relaunch carries. Swift (Snapshot.swift, LaunchFlags.swift) only
//! calls these; it keeps no second reading of `--resume`, `--continue` or the argument-arity table.
use tally_terminal_host::start_mode::{self as sm, Arity, StartMode};

#[derive(uniffi::Record)]
pub struct FfiResumeSelectors {
    pub values: Vec<String>,
    pub bare: bool,
    /// The value the last occurrence carried: the conversation named (the CLI keeps the last one).
    pub chosen: Option<String>,
    /// Any `--resume` / `-r` at all, and the other start flags standing where a flag stands.
    pub picked: bool,
    pub print: bool,
    pub fork: bool,
    pub continues: bool,
}

/// What the options say about `--resume` / `-r`: every value in typed order, whether the last one is bare, and the one that counts.
#[uniffi::export]
pub fn terminal_host_resume_selectors(args: Vec<String>) -> FfiResumeSelectors {
    let s = sm::selectors(&args);
    FfiResumeSelectors { values: s.values, bare: s.bare, chosen: s.chosen, picked: s.picked, print: s.print, fork: s.fork, continues: s.continues }
}

/// Whether the launch opens Claude Code's picker: the last `--resume` / `-r` has no value.
#[uniffi::export]
pub fn terminal_host_opens_resume_picker(args: Vec<String>) -> bool {
    sm::opens_picker(&args)
}

#[derive(uniffi::Record)]
pub struct FfiStartMode {
    /// `fresh`, `picker`, `by_id`, `continue`, `search`, `fork` or `print`.
    pub kind: String,
    /// The id or search term, for `by_id` and `search`.
    pub value: String,
}

/// The start mode the options ask for.
#[uniffi::export]
pub fn terminal_host_start_mode(args: Vec<String>) -> FfiStartMode {
    let (kind, value) = match sm::start_mode(&args) {
        StartMode::Fresh => ("fresh", String::new()),
        StartMode::Picker => ("picker", String::new()),
        StartMode::ById(id) => ("by_id", id),
        StartMode::Continue => ("continue", String::new()),
        StartMode::Search(term) => ("search", term),
        StartMode::Fork => ("fork", String::new()),
        StartMode::Print => ("print", String::new()),
    };
    FfiStartMode { kind: kind.into(), value }
}

/// Whether `id` is a full session id (`8-4-4-4-12` hex), as opposed to a name that is only a safe file name.
#[uniffi::export]
pub fn terminal_host_is_session_uuid(id: String) -> bool {
    sm::is_session_uuid(&id)
}

/// The launch args a relaunch runs with (jettoai/tally#30: a picker nobody chose from stays a picker).
#[uniffi::export]
pub fn terminal_host_relaunch_args(args: Vec<String>, session_id: Option<String>, same_account: bool, fork: bool, fresh: bool) -> Vec<String> {
    sm::relaunch_args(&args, session_id.as_deref(), same_account, fork, fresh)
}

#[derive(uniffi::Record)]
pub struct FfiPositionals {
    pub options: Vec<String>,
    pub positionals: Vec<String>,
}

/// The words before a bare `--` split into the options (with their values) and the positionals.
#[uniffi::export]
pub fn terminal_host_split_positionals(args: Vec<String>) -> FfiPositionals {
    let (options, positionals) = sm::split_positionals(&args);
    FfiPositionals { options, positionals }
}

/// `args` minus the given value-taking flags and their values; the tail from a bare `--` untouched.
#[uniffi::export]
pub fn terminal_host_removing_flag_pairs(args: Vec<String>, flags: Vec<String>) -> Vec<String> {
    sm::removing_flag_pairs(&args, &flags)
}

/// `args` without a hand-typed `--continue` / `-c` / `--resume <id>` / `-r <id>`, options only.
#[uniffi::export]
pub fn terminal_host_removing_hand_typed_session(args: Vec<String>) -> Vec<String> {
    sm::removing_hand_typed_session(&args)
}

/// Whether this evidence (`argv`, `request`, `fork`, `statusline`, `session_start`; any other word names nothing) may
/// name a conversation for this act (`carry`, `pin`, `publish`, `send`, `joinkey`, `cap`): identity.rs.
#[uniffi::export]
pub fn terminal_host_identity_permits(evidence: String, act: String) -> bool {
    tally_terminal_host::identity::permits(&evidence, &act)
}

fn word(a: Arity) -> &'static str {
    match a {
        Arity::Zero => "zero",
        Arity::One => "one",
        Arity::Optional => "optional",
        Arity::Variadic => "variadic",
    }
}

/// How many words a flag takes: `zero`, `one`, `optional` or `variadic`.
#[uniffi::export]
pub fn terminal_host_child_flag_arity(flag: String) -> String {
    word(sm::arity(&flag)).into()
}

/// The flags of one arity word that the table lists by name (`one` is the default and lists none).
#[uniffi::export]
pub fn terminal_host_child_flags(arity: String) -> Vec<String> {
    let names: Vec<&str> = match arity.as_str() {
        "zero" => sm::zero_value_flags(),
        "optional" => sm::OPTIONAL_VALUE_FLAGS.to_vec(),
        "variadic" => sm::VARIADIC_FLAGS.to_vec(),
        _ => vec![],
    };
    names.into_iter().map(String::from).collect()
}

/// What the supervisor knows about one window at the moment it would stop the child (identity.rs).
#[derive(uniffi::Record)]
pub struct FfiResumeFacts {
    pub fresh: bool,
    pub flags_keep_conversation: bool,
    pub picker_launch: bool,
    pub picker_untouched: bool,
    pub carry_vouched: bool,
    pub file_readable: bool,
    /// `LaunchIdentity` says the window may have moved conversations and nobody confirmed which.
    #[uniffi(default = false)]
    pub identity_blocked: bool,
}

/// The one answer for every door that ends a child: `carry`, `picker`, `fresh` or `wait`.
#[uniffi::export]
pub fn terminal_host_resume_decision(facts: FfiResumeFacts) -> String {
    use tally_terminal_host::identity::{decide, resume_word, Facts};
    let f = Facts {
        fresh: facts.fresh,
        flags_keep_conversation: facts.flags_keep_conversation,
        picker_launch: facts.picker_launch,
        picker_untouched: facts.picker_untouched,
        carry_vouched: facts.carry_vouched,
        file_readable: facts.file_readable,
        identity_blocked: facts.identity_blocked,
    };
    resume_word(decide(f)).to_string()
}
