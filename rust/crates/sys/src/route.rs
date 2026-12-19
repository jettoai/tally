//! Which root words `tally` answers itself, before any setup (snapshot, git cache, hooks, state
//! directories). Swift keeps the text of the root help (`tallyUsage`); this decides when it is shown.
//! Only the FIRST word counts: `tally claude -- --help` belongs to the provider.

/// The manual `tally --skill` prints: always the manual of the CLI that carries it.
pub const SKILL_MANUAL: &str = include_str!("skill.md");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RootRoute {
    /// `help`, `--help`, `-h`: print the usage on stdout, exit 0.
    Help,
    /// `--skill`: print `SKILL_MANUAL`, exit 0.
    Skill,
    /// Everything else goes on to the dispatch.
    Dispatch,
}

pub fn root_route<S: AsRef<str>>(args: &[S]) -> RootRoute {
    match args.first().map(AsRef::as_ref) {
        Some("help" | "--help" | "-h") => RootRoute::Help,
        Some("--skill") => RootRoute::Skill,
        _ => RootRoute::Dispatch,
    }
}

/// One `--help` gate registration (Swift's `CLIHelpEntry` minus the usage closure): `leading` means
/// only `<path> --help` asks, because a later `--help` belongs to what the command passes on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelpEntry {
    pub path: Vec<String>,
    pub leading: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryRoute {
    /// The usage of `entries[i]`, exit 0, before anything runs.
    Usage(usize),
    Help,
    Skill,
    Dispatch,
}

/// The one question asked before any setup: is this a request for usage? Longest registered prefix
/// wins; everything after a bare `--` is the provider's. Then the root words (`root_route`).
pub fn entry_route<S: AsRef<str>>(args: &[S], entries: &[HelpEntry]) -> EntryRoute {
    match help_entry(args, entries) {
        Some(i) => EntryRoute::Usage(i),
        None => match root_route(args) {
            RootRoute::Help => EntryRoute::Help,
            RootRoute::Skill => EntryRoute::Skill,
            RootRoute::Dispatch => EntryRoute::Dispatch,
        },
    }
}

fn help_entry<S: AsRef<str>>(args: &[S], entries: &[HelpEntry]) -> Option<usize> {
    let args: Vec<&str> = args.iter().map(AsRef::as_ref).collect();
    let via_help_word = args.first() == Some(&"help");
    let asked: Vec<&str> = if via_help_word {
        args[1..].iter().copied().take_while(|a| !a.starts_with('-')).collect()
    } else {
        let front = &args[..args.iter().position(|a| *a == "--").unwrap_or(args.len())];
        if !front.iter().any(|a| matches!(*a, "--help" | "-h")) {
            return None;
        }
        front.iter().copied().take_while(|a| !a.starts_with('-')).collect()
    };
    if asked.is_empty() {
        return None;
    }
    let mut hit: Option<usize> = None;
    for (i, e) in entries.iter().enumerate() {
        let matches = e.path.len() <= asked.len() && e.path.iter().zip(&asked).all(|(p, a)| p == a);
        if matches && hit.is_none_or(|h| e.path.len() > entries[h].path.len()) {
            hit = Some(i);
        }
    }
    let e = &entries[hit?];
    if e.leading && !via_help_word && !args.get(e.path.len()).is_some_and(|a| matches!(*a, "--help" | "-h")) {
        return None;
    }
    hit
}

/// The part of the root usage `text` that describes `path`: every block (a `  tally <words>` line and its
/// continuation lines) whose command words start with it. A path with no block of its own falls back to
/// its parent's block, and one nothing describes still gets an honest one-liner.
pub fn usage_section(path: &[String], text: &str) -> String {
    let mut blocks: Vec<(Vec<Vec<&str>>, String)> = Vec::new();
    for line in text.split('\n') {
        if let Some(rest) = line.strip_prefix("  tally ") {
            let head = rest.split("  ").next().unwrap_or("");
            let key = head
                .split(' ')
                .filter(|t| !t.is_empty())
                .take_while(|t| !t.starts_with(['[', '<', '-', '\'']))
                .map(|t| t.split('|').filter(|w| !w.is_empty()).collect())
                .collect();
            blocks.push((key, line.to_string()));
        } else if line.starts_with(' ') {
            if let Some(last) = blocks.last_mut() {
                last.1 += &format!("\n{line}");
            }
        }
    }
    for len in (1..=path.len()).rev() {
        let hits: Vec<&str> = blocks
            .iter()
            .filter(|(key, _)| key.len() >= len && path[..len].iter().zip(key).all(|(p, k)| k.contains(&p.as_str())))
            .map(|(_, text)| text.as_str())
            .collect();
        if !hits.is_empty() {
            return format!("usage:\n{}", hits.join("\n"));
        }
    }
    format!("usage:\n  tally {}\n    `tally help` lists every command", path.join(" "))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route(args: &[&str]) -> RootRoute {
        root_route(args)
    }

    #[test]
    fn root_words_answer_before_setup() {
        for word in ["help", "--help", "-h"] {
            assert_eq!(route(&[word]), RootRoute::Help, "{word}");
        }
        assert_eq!(route(&["help", "unknown-word"]), RootRoute::Help);
        assert_eq!(route(&["--skill"]), RootRoute::Skill);
    }

    #[test]
    fn everything_else_is_dispatched_untouched() {
        assert_eq!(route(&[]), RootRoute::Dispatch);
        assert_eq!(route(&["claude", "--", "--help"]), RootRoute::Dispatch);
        assert_eq!(route(&["claude", "--help"]), RootRoute::Dispatch);
        assert_eq!(route(&["codex", "-h"]), RootRoute::Dispatch);
        assert_eq!(route(&["status", "--skill"]), RootRoute::Dispatch);
        assert_eq!(route(&["--", "--help"]), RootRoute::Dispatch);
        assert_eq!(route(&["--skills"]), RootRoute::Dispatch);
    }

    fn entry(path: &str, leading: bool) -> HelpEntry {
        HelpEntry { path: path.split_whitespace().map(String::from).collect(), leading }
    }

    fn table() -> Vec<HelpEntry> {
        vec![entry("worktree", false), entry("worktree remove", false), entry("attach", true), entry("session send", false)]
    }

    #[test]
    fn help_answers_with_the_longest_registered_prefix_and_never_past_a_double_dash() {
        let at = |args: &[&str]| entry_route(args, &table());
        assert_eq!(at(&["worktree", "remove", "x", "--help"]), EntryRoute::Usage(1));
        assert_eq!(at(&["worktree", "bogus", "--help"]), EntryRoute::Usage(0), "a registered first word is enough");
        assert_eq!(at(&["help", "worktree", "remove"]), EntryRoute::Usage(1));
        assert_eq!(at(&["worktree", "--", "--help"]), EntryRoute::Dispatch, "after a bare -- the words are not ours");
        assert_eq!(at(&["worktree", "--help", "--", "x"]), EntryRoute::Usage(0));
        assert_eq!(at(&["session", "send", "-h"]), EntryRoute::Usage(3));
        assert_eq!(at(&["session", "--help"]), EntryRoute::Dispatch, "no entry of that name: not ours");
        assert_eq!(at(&["claude", "--help"]), EntryRoute::Dispatch, "provider passthrough");
    }

    #[test]
    fn a_leading_entry_answers_only_when_the_flag_comes_first_or_the_help_word_is_used() {
        let at = |args: &[&str]| entry_route(args, &table());
        assert_eq!(at(&["attach", "--help"]), EntryRoute::Usage(2));
        assert_eq!(at(&["attach", "-h"]), EntryRoute::Usage(2));
        assert_eq!(at(&["attach", "t1", "--help"]), EntryRoute::Dispatch);
        assert_eq!(at(&["help", "attach"]), EntryRoute::Usage(2));
    }

    #[test]
    fn root_words_still_answer_when_no_entry_does() {
        assert_eq!(entry_route(&["help"], &table()), EntryRoute::Help);
        assert_eq!(entry_route(&["help", "nothing"], &table()), EntryRoute::Help);
        assert_eq!(entry_route(&["--help"], &table()), EntryRoute::Help);
        assert_eq!(entry_route(&["--skill"], &table()), EntryRoute::Skill);
        assert_eq!(entry_route::<&str>(&[], &[]), EntryRoute::Dispatch);
    }

    #[test]
    fn usage_comes_from_the_block_then_the_parent_then_a_one_liner() {
        let text = "usage:\n  tally project set <dir>  set it\n    more set\n  tally switch|account [x]\n  tally status";
        let words = |s: &str| s.split_whitespace().map(String::from).collect::<Vec<_>>();
        assert_eq!(usage_section(&words("project set"), text), "usage:\n  tally project set <dir>  set it\n    more set");
        assert_eq!(usage_section(&words("project show"), text), "usage:\n  tally project set <dir>  set it\n    more set", "parent block");
        assert_eq!(usage_section(&words("account"), text), "usage:\n  tally switch|account [x]", "alternatives");
        assert_eq!(usage_section(&words("zzz yyy"), text), "usage:\n  tally zzz yyy\n    `tally help` lists every command");
    }

    #[test]
    fn manual_fits_sixty_lines_and_has_no_em_dash() {
        assert!(SKILL_MANUAL.lines().count() <= 60, "{}", SKILL_MANUAL.lines().count());
        assert!(!SKILL_MANUAL.contains('\u{2014}'));
        // Guard words: each one is a fact checked against the source when the manual was written.
        for needed in [
            "tally session list", "--wait", "completed", "read only", "transport.written", "completion.resultText.text",
            "--home and --thread", "200 UTF-8", "read_screen", "1 to 900, default 180", "--no-queue",
            "events --deliver-once", "inbox post|claim|ack|release|recover", "resend only when it is `nothing`",
            "A bare word such as baton", "the selector REACH prints", "restart it to make it addressable",
            "cannot be combined with --wait", "`interrupted`, `failed` and `unconfirmed`", "safe to",
            "events --since <n> | --follow", "--project <absolute-dir> --id <id>", "sessions[].state and card",
            "--keep-running",
        ] {
            assert!(SKILL_MANUAL.contains(needed), "{needed}");
        }
    }
}
