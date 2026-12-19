//! Whether `tally <claude|codex|start> --keep-running ...` may open a window of its own, decided
//! before anything is started, so a refused launch leaves no tmux server, socket or binding behind.
//! The words are the ones the Swift launcher used to say; the order is the rule: Gemini, then no
//! terminal, then a one-shot run, then (asked of the launch decision, in Swift) no supervisor.

use crate::herdr_core;
use std::path::Path;

pub const FLAG: &str = "--keep-running";
const COMMANDS: [&str; 3] = ["claude", "codex", "start"];
const PRINT_FLAGS: [&str; 2] = ["--print", "-p"];

#[derive(Debug, PartialEq, Eq)]
pub enum Decision {
    /// The flag is absent (or only the provider's own prompt carries it): an ordinary launch.
    NotRequested,
    /// Refused, exit code 2.
    Refused(String),
    /// The arguments the window's pane runs: the flag is gone.
    Keep(Vec<String>),
}

/// The flag counts only before a bare `--` (after it the words are the provider's own prompt).
pub fn decide(arguments: &[String], interactive: bool) -> Decision {
    if !arguments.first().is_some_and(|w| COMMANDS.contains(&w.as_str())) {
        return Decision::NotRequested;
    }
    let end = arguments.iter().position(|a| a == "--").unwrap_or(arguments.len());
    if !arguments[..end].iter().any(|a| a == FLAG) {
        return Decision::NotRequested;
    }
    let inner: Vec<String> = arguments[..end].iter().filter(|a| *a != FLAG).chain(&arguments[end..]).cloned().collect();
    let options = &inner[..inner.iter().position(|a| a == "--").unwrap_or(inner.len())];
    let refusal = if inner[0] == "start" && gemini_start_args(&inner[1..]).is_some() {
        "--keep-running does not apply to Gemini: Tally does not supervise it, so no address would exist for tally attach to come back to"
    } else if !interactive {
        "--keep-running needs a terminal: stdin, stdout and stderr must all be one, so there is a screen to come back to"
    } else if options.iter().any(|a| PRINT_FLAGS.contains(&a.as_str())) {
        "--keep-running does not apply to a one-shot run (--print): there is no window to keep"
    } else {
        return Decision::Keep(inner);
    };
    Decision::Refused(refusal.into())
}

/// `tally start --provider gemini [--] args...`: the arguments Gemini gets (one leading `--` dropped),
/// or None for any other start. `args` are the words after `start`.
pub fn gemini_start_args(args: &[String]) -> Option<Vec<String>> {
    if args.len() < 2 || args[0] != "--provider" || args[1] != "gemini" {
        return None;
    }
    let rest = &args[2..];
    Some(rest.strip_prefix(&["--".to_string()]).unwrap_or(rest).to_vec())
}

/// Whether `<provider> <args>` is `tally codex model-resolve ...`: a tool that answers and is no session.
pub fn codex_tool_command(provider: &str, args: &[String]) -> bool {
    provider == "codex" && args.first().is_some_and(|a| a == "model-resolve")
}

/// The word and exit code that end a `--keep-running` launch of a tool command, or None. `provider` is the
/// effective one (a bare `start` resolves to the project's default, which may be Codex).
pub fn keep_running_tool_refusal(provider: &str, args: &[String]) -> Option<(String, i32)> {
    if codex_tool_command(provider, args) { unsupervised("one_shot", "bare").map(|t| (t, 2)) } else { None }
}

/// Why a launch no supervisor will watch cannot be kept running (exit code 2), or None when one will.
/// `supervision` is `handoff`, `monitor`, `opted_out`, `hand_pinned`, `no_account_row` or `one_shot`;
/// `route` is `exported_home`, `pin_home` or anything else. A word not listed is refused.
pub fn unsupervised(supervision: &str, route: &str) -> Option<String> {
    let tail = "This launch has no address for tally attach. ";
    Some(match (supervision, route) {
        ("handoff" | "monitor", _) => return None,
        ("opted_out", _) => format!(
            "--keep-running requires a supervised session. With handoff disabled, {}Remove --no-handoff or unset TALLY_AUTO_HANDOFF, then retry.",
            tail.to_lowercase()
        ),
        ("hand_pinned", "exported_home") => format!(
            "--keep-running cannot be used with CLAUDE_CONFIG_DIR set for this launch. {tail}Unset CLAUDE_CONFIG_DIR and retry, or run without --keep-running to use that home."
        ),
        ("hand_pinned", _) => format!(
            "--keep-running cannot be used with --account for Claude. {tail}Omit --account to let Tally choose, or run without --keep-running to use that account."
        ),
        ("no_account_row", "pin_home") => format!(
            "--keep-running cannot use a pinned Claude account missing from Tally's account list. {tail}Sign in to that account in Tally or clear the pin, then retry."
        ),
        ("no_account_row", _) => format!(
            "--keep-running needs an eligible Claude account in Tally. {tail}Open Tally to sign in or select an eligible account, then retry."
        ),
        _ => "--keep-running requires an interactive session. This command has no address for tally attach. Start an interactive session or run this command without --keep-running.".into(),
    })
}

/// Whether this process runs in a herdr Core terminal that `tally attach` can come back to, shown on
/// the core's own socket. Such a launch keeps the host it is already in instead of opening a tmux.
pub fn inside_bound_core(terminal: Option<&str>, socket: Option<&str>) -> bool {
    inside_bound_core_with(terminal, socket, &herdr_core::REAL)
}

pub fn inside_bound_core_with(terminal: Option<&str>, socket: Option<&str>, world: &herdr_core::World) -> bool {
    let (Some(id), Some(socket)) = (terminal.filter(|s| !s.is_empty()), socket.filter(|s| !s.is_empty())) else { return false };
    let me = std::process::id();
    let Some(tty) = (world.tty_of)(me) else { return false };
    herdr_core::bind(Path::new(socket), id, me, &tty, world).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn the_flag_counts_before_a_bare_double_dash_and_only_on_the_three_commands() {
        assert_eq!(decide(&words("claude --keep-running --model opus"), true), Decision::Keep(words("claude --model opus")));
        assert_eq!(decide(&words("codex resume --keep-running"), true), Decision::Keep(words("codex resume")));
        assert_eq!(decide(&words("claude --keep-running -- fix --keep-running"), true), Decision::Keep(words("claude -- fix --keep-running")));
        for none in ["claude --model opus", "status --keep-running", "claude -- --keep-running", ""] {
            assert_eq!(decide(&words(none), true), Decision::NotRequested, "{none}");
        }
    }

    #[test]
    fn the_refusals_come_in_the_order_gemini_terminal_print() {
        let said = |s: &str, tty| match decide(&words(s), tty) {
            Decision::Refused(t) => t,
            other => format!("{other:?}"),
        };
        assert!(said("start --provider gemini --keep-running -p", false).contains("Gemini"));
        assert!(said("claude --keep-running -p hi", false).contains("needs a terminal"));
        assert!(said("claude --keep-running -p hi", true).contains("(--print)"));
        assert!(said("claude --keep-running --print", true).contains("(--print)"));
        assert_eq!(decide(&words("claude --keep-running -- -p"), true), Decision::Keep(words("claude -- -p")));
        assert!(matches!(decide(&words("start --keep-running"), true), Decision::Keep(_)));
    }

    #[test]
    fn an_unsupervised_launch_is_said_in_the_words_of_its_route() {
        assert_eq!(unsupervised("handoff", "pick"), None);
        assert_eq!(unsupervised("monitor", "exported_home"), None);
        assert!(unsupervised("hand_pinned", "exported_home").unwrap().starts_with("--keep-running cannot be used with CLAUDE_CONFIG_DIR set"));
        assert!(unsupervised("hand_pinned", "account_flag").unwrap().contains("--account for Claude"));
        assert!(unsupervised("no_account_row", "pin_home").unwrap().contains("pinned Claude account missing"));
        assert!(unsupervised("no_account_row", "bare").unwrap().contains("needs an eligible Claude account"));
        assert!(unsupervised("opted_out", "bare").unwrap().contains("With handoff disabled, this launch has no address"));
        assert!(unsupervised("one_shot", "bare").unwrap().contains("requires an interactive session"));
        assert!(unsupervised("anything else", "bare").is_some());
    }

    #[test]
    fn gemini_gets_its_own_arguments_with_one_leading_double_dash_dropped() {
        assert_eq!(gemini_start_args(&words("--provider gemini -- --model x")), Some(words("--model x")));
        assert_eq!(gemini_start_args(&words("--provider gemini")), Some(vec![]));
        assert_eq!(gemini_start_args(&words("--provider gemini -m x")), Some(words("-m x")));
        assert_eq!(gemini_start_args(&words("--provider gemini -- -- x")), Some(words("-- x")), "only one is dropped");
        assert_eq!(gemini_start_args(&words("--provider gemini x --")), Some(words("x --")), "only a leading one");
        for other in ["--provider codex", "--model --provider gemini", "--provider", ""] {
            assert_eq!(gemini_start_args(&words(other)), None, "{other}");
        }
    }

    #[test]
    fn a_codex_tool_command_is_refused_as_a_one_shot_and_nothing_else_is() {
        let said = keep_running_tool_refusal("codex", &words("model-resolve --catalog x"));
        assert_eq!(said, Some(("--keep-running requires an interactive session. This command has no address for tally attach. Start an interactive session or run this command without --keep-running.".into(), 2)));
        for (provider, args) in [("claude", "model-resolve"), ("codex", "--model x"), ("codex", ""), ("codex", "resume model-resolve")] {
            assert_eq!(keep_running_tool_refusal(provider, &words(args)), None, "{provider} {args}");
        }
    }

    #[test]
    fn no_terminal_variables_means_no_core() {
        assert!(!inside_bound_core(None, Some("/x")));
        assert!(!inside_bound_core(Some("t1"), Some("")));
    }
}
