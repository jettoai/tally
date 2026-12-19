//! The Codex launch argument vector, read the way codex's own parser (clap) reads it
//! (rust-v0.174.0 codex-rs/utils/cli/src/shared_options.rs). ONE walk answers every question Tally
//! asks about a launch: which model it names, which `-c` overrides and profile it carries, whether it
//! already said what it may do, which working root it moves to, and which words are positional.
//!
//! The value-taking options are `-c -i -m -p -s -C -a` and their long names. Each takes a value in
//! three spellings: separated (`-p work`, `--profile work`), joined (`--profile=work`, `-p=work`) and
//! attached (`-pwork`, short only). A separated value is the next word whatever it looks like, and a
//! consumed value is never read again as a flag (`-c -C/absent` is a config value, not a working
//! root); for the name options (`-m`, `-p`) a separated value that reads as an option is no name
//! (`-p --last` is a profile option with no readable name). Options are read before and after a subcommand
//! (`resume <uuid> -pwork` is a profile), and after a bare `--` every word is a literal positional.
//!
//! `-i/--image` is variadic in its separated spelling: every following word up to the next option is
//! one of its values; the joined and attached spellings carry exactly one (measured on codex 0.153.4:
//! `codex -i a.png doctor` starts the interactive session, `codex --image=a.png doctor` runs the doctor).
//! Other short clusters are not unpacked (codex declares no cluster that matters).

/// What a launch said about `-p/--profile`: nothing, a name, or an option with no readable name.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Profile {
    #[default]
    Absent,
    Named(String),
    /// The option is there but no name can be read off it (`-p` last, `-p --last`, `-p=`).
    Invalid,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LaunchArgs {
    /// The first word that is neither an option nor an option's value, before any bare `--`.
    pub first_positional: Option<String>,
    /// Every positional word in order, those after a bare `--` included.
    pub positionals: Vec<String>,
    pub positionals_before_delimiter: usize,
    pub delimited: bool,
    /// The launch named the model axis in any spelling (`-m`, `--model`, `-c model=...`).
    pub model_named: bool,
    /// The model that names resolves to; a typed flag outranks a `-c model=` override.
    pub model: Option<String>,
    /// Every `-c/--config` override with a readable `key=value`, in the order typed.
    pub overrides: Vec<(String, String)>,
    pub profile: Profile,
    /// The last `-C/--cd` value.
    pub working_dir: Option<String>,
    /// The launch already stated a permission: `-s`, `-a`, `-p`, the bypass flags, `--approve-for-me`
    /// or a `-c sandbox_mode=` / `-c approval_policy=` override.
    pub permission_typed: bool,
    /// `-i/--image` or one of the remote options is present.
    pub image_or_remote: bool,
    /// An option this reader does not carry (outside the value options and the six bare flags below),
    /// or a value option with no readable value.
    pub unknown_option: bool,
    /// Index in the argument vector of every positional word, those after a bare `--` included.
    pub positional_indices: Vec<usize>,
    /// Index of the bare `--` itself.
    pub delimiter_index: Option<usize>,
}

const BARE_FLAGS: [&str; 6] = [
    "--no-alt-screen", "--search", "--oss", "--approve-for-me",
    "--dangerously-bypass-approvals-and-sandbox", "--yolo",
];
const PERMISSION_FLAGS: [&str; 3] = ["--approve-for-me", "--dangerously-bypass-approvals-and-sandbox", "--yolo"];
const LONG_VALUE: [&str; 13] = [
    "config", "enable", "disable", "remote", "remote-auth-token-env", "image", "model", "local-provider",
    "profile", "sandbox", "cd", "add-dir", "ask-for-approval",
];

/// Whether clap reads this word as an option rather than as somebody's value. A lone "-" is codex's
/// "read the prompt from stdin" and belongs to whatever is collecting values.
fn reads_as_option(word: &str) -> bool {
    word.starts_with('-') && word != "-"
}

fn short_name(c: char) -> Option<&'static str> {
    Some(match c {
        'c' => "config",
        'i' => "image",
        'm' => "model",
        'p' => "profile",
        's' => "sandbox",
        'C' => "cd",
        'a' => "ask-for-approval",
        _ => return None,
    })
}

/// (option name, value carried inside the token) for a word that reads as an option; the name is
/// `None` for a flag that takes no value.
fn split_option(word: &str) -> (Option<&'static str>, Option<String>) {
    if let Some(long) = word.strip_prefix("--") {
        let (name, value) = match long.split_once('=') {
            Some((name, value)) => (name, Some(value.to_string())),
            None => (long, None),
        };
        return (LONG_VALUE.iter().copied().find(|n| *n == name), value);
    }
    let mut chars = word[1..].chars();
    let Some(name) = chars.next().and_then(short_name) else { return (None, None) };
    let rest = chars.as_str();
    let rest = rest.strip_prefix('=').unwrap_or(rest);
    (Some(name), if word.len() > 2 { Some(rest.to_string()) } else { None })
}

/// One TOML scalar as codex reads it: the space around it is the parser's to ignore, and a wrapping
/// pair of quotes delimits a string rather than belonging to it.
fn toml_scalar(text: &str) -> String {
    let t = text.trim();
    match t.chars().next() {
        Some(q @ ('"' | '\'')) if t.len() > 1 && t.ends_with(q) => t[1..t.len() - 1].to_string(),
        _ => t.to_string(),
    }
}

/// `key=value` split on its first `=`; None when there is no `=` or the key is empty. codex parses the
/// rest as TOML, so `-c 'sandbox_mode = "read-only"'` is the same override as `-c sandbox_mode=read-only`
/// (measured on 0.153.4: `codex doctor` reports `approval policy Never` for the spaced spelling). A
/// wrapping pair of quotes is stripped from the key too, though 0.153.4 does not honour one: reading it
/// as an override anyway is the safe direction (the launch stands down and codex's own configuration
/// decides). The attached spelling `-c=key=value` leaves a leading `=` that is dropped here.
fn config_override(text: &str) -> Option<(String, String)> {
    let bare = text.strip_prefix('=').unwrap_or(text);
    let (key, value) = bare.split_once('=')?;
    let key = toml_scalar(key);
    (!key.is_empty()).then(|| (key, toml_scalar(value)))
}

pub fn parse(args: &[String]) -> LaunchArgs {
    let mut out = LaunchArgs::default();
    let mut model_flag: Option<Option<String>> = None;
    let mut profile_invalid = false;
    let mut i = 0;
    while i < args.len() {
        let word = args[i].as_str();
        i += 1;
        if out.delimited {
            out.positionals.push(word.to_string());
            out.positional_indices.push(i - 1);
            continue;
        }
        if word == "--" {
            out.delimited = true;
            out.delimiter_index = Some(i - 1);
            continue;
        }
        if !reads_as_option(word) {
            if out.first_positional.is_none() {
                out.first_positional = Some(word.to_string());
            }
            out.positionals.push(word.to_string());
            out.positional_indices.push(i - 1);
            out.positionals_before_delimiter += 1;
            continue;
        }
        let (name, inline) = split_option(word);
        let Some(name) = name else {
            if PERMISSION_FLAGS.contains(&word) {
                out.permission_typed = true;
            }
            out.unknown_option |= !BARE_FLAGS.contains(&word);
            continue;
        };
        let (value, separated) = match inline {
            Some(v) => (Some(v), false),
            None if name == "image" => {
                // Every word up to the next option is one of this option's values.
                let first = args.get(i).filter(|w| !reads_as_option(w)).cloned();
                while args.get(i).is_some_and(|w| !reads_as_option(w)) {
                    i += 1;
                }
                (first, true)
            }
            // A separated value is the next word whatever it looks like: it is consumed, never read as a flag.
            None => {
                let next = args.get(i).cloned();
                if next.is_some() {
                    i += 1;
                }
                (next, true)
            }
        };
        // For the options whose value is a name, a separated value that reads as an option is no name.
        let flaglike = separated && matches!(name, "model" | "profile") && value.as_deref().is_some_and(reads_as_option);
        out.unknown_option |= value.is_none() || flaglike;
        let value = value.filter(|_| !flaglike);
        match name {
            "config" => {
                if let Some((key, val)) = value.as_deref().and_then(config_override) {
                    out.permission_typed |= key == "sandbox_mode" || key == "approval_policy";
                    out.overrides.push((key, val));
                }
            }
            "model" => model_flag = Some(value.filter(|v| !v.is_empty())),
            "profile" => {
                out.permission_typed = true;
                match value.filter(|v| !v.is_empty()) {
                    Some(name) => out.profile = Profile::Named(name),
                    None => profile_invalid = true,
                }
            }
            "sandbox" | "ask-for-approval" => out.permission_typed = true,
            "cd" => out.working_dir = value.filter(|v| !v.is_empty()).or(out.working_dir),
            "image" | "remote" | "remote-auth-token-env" => out.image_or_remote = true,
            _ => {}
        }
    }
    if profile_invalid {
        out.profile = Profile::Invalid;
    }
    // The flag OUTRANKS the override when a launch types both (measured off codex exec's own banner).
    let from_override = out.overrides.iter().rev().find(|(k, _)| k == "model").map(|(_, v)| v.clone());
    out.model_named = model_flag.is_some() || from_override.is_some();
    out.model = match model_flag {
        Some(flag) => flag,
        None => from_override.filter(|v| !v.is_empty()),
    };
    out
}

/// The argument vector a self-update relaunch runs, or None when it cannot be replayed safely: the
/// original options in their original order and scope, any one-shot prompt dropped (it was already
/// sent), and, for a conversation (`thread`), `resume <thread>` where the original `resume` stood
/// (or last when it had none). Without a thread only a vector with no positional word is replayed.
pub fn restart_args(args: &[String], thread: Option<&str>) -> Option<Vec<String>> {
    let parsed = parse(args);
    if parsed.unknown_option || parsed.image_or_remote || parsed.profile == Profile::Invalid {
        return None;
    }
    let positions = &parsed.positional_indices;
    let Some(thread) = thread else {
        return positions.is_empty().then(|| args.to_vec());
    };
    let split = if parsed.first_positional.as_deref() == Some("resume") {
        // `resume <id> [prompt]`: the id must be this thread.
        if parsed.positionals_before_delimiter < 2
            || positions.len() > 3
            || !parsed.positionals[1].eq_ignore_ascii_case(thread)
        {
            return None;
        }
        positions[0]
    } else {
        // Only a bare prompt may be dropped; two words could be a subcommand and its argument.
        if positions.len() > 1 {
            return None;
        }
        args.len()
    };
    let kept = |i: &usize| parsed.delimiter_index != Some(*i) && !positions.contains(i);
    let mut next: Vec<String> = (0..split).filter(kept).map(|i| args[i].clone()).collect();
    next.extend(["resume".to_owned(), thread.to_owned()]);
    next.extend((split..args.len()).filter(kept).map(|i| args[i].clone()));
    Some(next)
}

/// `restart_args` for a relaunch onto a Codex that was upgraded under the window (#34): the same vector,
/// with the last `check_for_update_on_startup` override `false` so the new Codex opens on the
/// conversation and not on its own update menu (and so Tally's launch preflight, which only runs when no
/// such override is typed, stays out of a replay).
pub fn restart_args_without_update_check(args: &[String], thread: Option<&str>) -> Option<Vec<String>> {
    let mut next = restart_args(args, thread)?;
    let last = parse(&next).overrides.into_iter().rev().find(|(key, _)| key == "check_for_update_on_startup");
    if last.is_none_or(|(_, value)| value != "false") {
        next.extend(["-c".to_owned(), "check_for_update_on_startup=false".to_owned()]);
    }
    Some(next)
}

/// A model or effort word that can ride a command line as one value: printable ASCII with no space
/// and no leading `-` (a separated value that reads as an option is no value to clap).
fn plain_word(word: &str) -> bool {
    !word.is_empty() && !word.starts_with('-') && word.bytes().all(|b| b.is_ascii_graphic())
}

/// A replay vector that also carries what the conversation is running on NOW. A `/model` typed in the
/// window is in the rollout's `turn_context` and nowhere in the launch vector, so a replay of the
/// vector alone resumes on the launch model. Each of the two is appended (`-m`, `-c
/// model_reasoning_effort=`) only when the vector does not already say the same thing; the last word
/// wins in codex, so appending is the override. `None` when a value was given but cannot be written
/// as one command-line word: the caller then does not reopen, rather than reopening on another model.
pub fn replay_with_session_model(mut args: Vec<String>, model: Option<&str>, effort: Option<&str>) -> Option<Vec<String>> {
    if model.is_some_and(|m| !plain_word(m)) || effort.is_some_and(|e| !plain_word(e)) {
        return None;
    }
    let parsed = parse(&args);
    if let Some(model) = model.filter(|m| parsed.model.as_deref() != Some(*m)) {
        args.extend(["-m".to_owned(), model.to_owned()]);
    }
    let typed = parsed.overrides.iter().rev().find(|(k, _)| k == "model_reasoning_effort").map(|(_, v)| v.as_str());
    if let Some(effort) = effort.filter(|e| typed != Some(*e)) {
        args.extend(["-c".to_owned(), format!("model_reasoning_effort={effort}")]);
    }
    Some(args)
}

#[cfg(test)]
mod replay_model_tests {
    use super::replay_with_session_model as replay;

    fn v(words: &[&str]) -> Vec<String> {
        words.iter().map(|w| w.to_string()).collect()
    }

    #[test]
    fn a_model_the_vector_does_not_name_is_appended_and_one_it_names_is_not() {
        let base = v(&["-s", "read-only", "resume", "T"]);
        assert_eq!(replay(base.clone(), Some("gpt-5.5"), None), Some(v(&["-s", "read-only", "resume", "T", "-m", "gpt-5.5"])));
        assert_eq!(replay(v(&["-m", "gpt-5.5", "resume", "T"]), Some("gpt-5.5"), None), Some(v(&["-m", "gpt-5.5", "resume", "T"])));
        // The window switched away from the launch model: the later word wins in codex.
        assert_eq!(
            replay(v(&["-m", "gpt-5.5", "resume", "T"]), Some("gpt-5.4"), None),
            Some(v(&["-m", "gpt-5.5", "resume", "T", "-m", "gpt-5.4"]))
        );
        // A `-c model=` override is the model the vector names, too.
        assert_eq!(replay(v(&["-c", "model=gpt-5.5"]), Some("gpt-5.5"), None), Some(v(&["-c", "model=gpt-5.5"])));
    }

    #[test]
    fn an_effort_is_compared_with_the_last_override_only() {
        assert_eq!(
            replay(v(&["resume", "T"]), None, Some("high")),
            Some(v(&["resume", "T", "-c", "model_reasoning_effort=high"]))
        );
        let same = v(&["-c", "model_reasoning_effort = \"high\"", "resume", "T"]);
        assert_eq!(replay(same.clone(), None, Some("high")), Some(same));
        // An earlier override that matches does not count once a later one differs.
        assert_eq!(
            replay(v(&["-c", "model_reasoning_effort=high", "-c", "model_reasoning_effort=low"]), None, Some("high")),
            Some(v(&["-c", "model_reasoning_effort=high", "-c", "model_reasoning_effort=low", "-c", "model_reasoning_effort=high"]))
        );
    }

    #[test]
    fn nothing_observed_changes_nothing_and_an_unwritable_value_refuses() {
        let base = v(&["-m", "x", "resume", "T"]);
        assert_eq!(replay(base.clone(), None, None), Some(base.clone()));
        for bad in ["", "-x", "two words", "caf\u{e9}"] {
            assert_eq!(replay(base.clone(), Some(bad), None), None, "model {bad:?}");
            assert_eq!(replay(base.clone(), None, Some(bad)), None, "effort {bad:?}");
        }
    }
}

#[cfg(test)]
mod restart_tests {
    use super::{restart_args, restart_args_without_update_check};
    const T: &str = "0199aaaa-bbbb-cccc-dddd-eeeeffff0001";

    fn v(words: &[&str]) -> Vec<String> {
        words.iter().map(|w| w.to_string()).collect()
    }

    #[test]
    fn the_upgrade_replay_ends_with_exactly_one_effective_update_check_off() {
        let off = ["-c", "check_for_update_on_startup=false"];
        // Absent: appended after the conversation, options and cwd base untouched, prompt dropped.
        assert_eq!(
            restart_args_without_update_check(&v(&["-C", "rel", "-m", "x", "old prompt"]), Some(T)),
            Some(v(&["-C", "rel", "-m", "x", "resume", T, off[0], off[1]]))
        );
        // Already false (any TOML spelling): left alone.
        let typed = v(&["-c", "check_for_update_on_startup = false", "resume", T]);
        assert_eq!(restart_args_without_update_check(&typed, Some(T)), restart_args(&typed, Some(T)));
        // True, or false then true: the appended one is the last word, so it is the effective one.
        for old in ["true", "false"] {
            let mut a = v(&["-c", &format!("check_for_update_on_startup={old}")]);
            if old == "false" {
                a.extend(v(&["-c", "check_for_update_on_startup=true"]));
            }
            let next = restart_args_without_update_check(&a, Some(T)).unwrap();
            assert_eq!(&next[next.len() - 2..], off);
        }
        // A vector that cannot be replayed, or whose resume id is another conversation, is refused.
        assert_eq!(restart_args_without_update_check(&v(&["--bogus"]), Some(T)), None);
        assert_eq!(restart_args_without_update_check(&v(&["resume", "0199aaaa-bbbb-cccc-dddd-eeeeffff0002"]), Some(T)), None);
    }

    #[test]
    fn empty_window_replays_options_and_refuses_a_prompt() {
        let a = v(&["-m", "gpt-x", "-c", "model_reasoning_effort=high", "--no-alt-screen"]);
        assert_eq!(restart_args(&a, None), Some(a.clone()));
        assert_eq!(restart_args(&v(&["-m", "x", "hello"]), None), None);
        assert_eq!(restart_args(&v(&["--", "hello"]), None), None);
    }

    #[test]
    fn bound_window_resumes_by_id_and_drops_the_prompt() {
        // No resume typed: options keep their order, the prompt after `--` is not replayed.
        assert_eq!(
            restart_args(&v(&["-s", "read-only", "-m", "x", "--", "do it"]), Some(T)),
            Some(v(&["-s", "read-only", "-m", "x", "resume", T]))
        );
        assert_eq!(restart_args(&v(&["-s", "read-only", "do it"]), Some(T)), Some(v(&["-s", "read-only", "resume", T])));
        // Options before and after the original `resume` stay on their own side of it.
        assert_eq!(
            restart_args(&v(&["-m", "x", "resume", T, "-c", "a=b", "--", "prompt"]), Some(T)),
            Some(v(&["-m", "x", "resume", T, "-c", "a=b"]))
        );
        // The id match ignores case; a different conversation, a subcommand pair or a picker is refused.
        assert!(restart_args(&v(&["resume", &T.to_uppercase()]), Some(T)).is_some());
        assert_eq!(restart_args(&v(&["resume", "0199aaaa-bbbb-cccc-dddd-eeeeffff0002"]), Some(T)), None);
        assert_eq!(restart_args(&v(&["resume"]), Some(T)), None);
        assert_eq!(restart_args(&v(&["fork", T]), Some(T)), None);
    }

    #[test]
    fn shapes_the_parser_does_not_carry_are_refused() {
        assert_eq!(restart_args(&v(&["--bogus"]), Some(T)), None);
        assert_eq!(restart_args(&v(&["-i", "a.png"]), None), None);
        assert_eq!(restart_args(&v(&["--remote", "x"]), None), None);
        assert_eq!(restart_args(&v(&["-p"]), None), None);
    }
}
