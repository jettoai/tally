//! Which provider a `tally session clear` reopens a window as. ONE table, read by the supervisor's
//! landing, the status capability column, the CLI version gate, the guarded clear and `ty clear`;
//! the facts it cannot know (is the target installed, will the launcher run it supervised) stay
//! with the caller, which asks them only of a target this table names.

/// The provider to reopen a `current` window as, or None to clear the way that provider always has.
///
/// A Claude window keeps its own `/clear` while Claude is the default (or nothing is declared). A
/// Codex window has no clear of its own, and Codex refuses a slash command typed into it, so its
/// only way to an empty conversation is a fresh window: the project's declared default when there
/// is one, Codex itself when there is none.
pub fn clear_reopen_target(current: &str, declared: Option<&str>) -> Option<String> {
    match (current, declared) {
        ("claude", Some("claude") | None) => None,
        (_, Some(declared)) => Some(declared.to_owned()),
        ("codex", None) => Some("codex".to_owned()),
        _ => None,
    }
}
