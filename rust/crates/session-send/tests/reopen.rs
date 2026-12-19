use tally_session_send::reopen::clear_reopen_target;

fn target(current: &str, declared: Option<&str>) -> Option<String> {
    clear_reopen_target(current, declared)
}

// Expected cells come from the table in the 0.85.152 plan and from what each provider can do, not
// from the function: Claude has its own /clear, Codex refuses a typed one.
#[test]
fn the_reopen_table_has_six_cells_and_only_codex_with_no_default_is_new() {
    assert_eq!(target("claude", None), None);
    assert_eq!(target("claude", Some("claude")), None);
    assert_eq!(target("claude", Some("codex")).as_deref(), Some("codex"));
    assert_eq!(target("codex", Some("claude")).as_deref(), Some("claude"));
    assert_eq!(target("codex", Some("codex")).as_deref(), Some("codex"));
    // The changed cell: a Codex window in a project that declared nothing reopens as Codex.
    assert_eq!(target("codex", None).as_deref(), Some("codex"));
}
