use tally_session_send::label::{self, labels, parse, Parsed};
use tally_session_send::refusal::{self, Subject, Surface};
use tally_session_send::result::{ErrorKind, Refusal};
use tally_session_send::resolve::{match_label, match_project_name, Candidate, Kind, NameMatch};

fn row(address: Option<&str>, pid: u32, dir: Option<&str>, provider: &str, state: &str) -> Candidate {
    Candidate {
        address: address.map(Into::into),
        pid: Some(pid),
        supervisor_pid: Some(pid + 1),
        directory: dir.map(Into::into),
        provider: Some(provider.into()),
        state: Some(state.into()),
        ..Default::default()
    }
}

/// A machine of 15 windows in the shape of the list sample: one Claude and one Codex in crm, a Codex
/// with no address yet, two Claude windows in one tally checkout, worktrees, a sleeping pair.
fn fifteen() -> Vec<Candidate> {
    let w = "/Users/a/workspace";
    vec![
        row(Some("td"), 100, Some("/Users/a/workspace/crm"), "claude", "idle"),
        row(Some("te"), 110, Some("/Users/a/workspace/crm"), "codex", "idle"),
        row(None, 120, Some("/Users/a/workspace/bigdata"), "codex", "idle"),
        row(Some("tc"), 130, Some("/Users/a/workspace/tally"), "claude", "working"),
        row(Some("tf"), 140, Some("/Users/a/workspace/tally"), "claude", "idle"),
        row(Some("tg"), 150, Some("/Users/a/workspace/tally"), "codex", "idle"),
        row(Some("th"), 160, Some("/Users/a/.claude"), "claude", "idle"),
        row(Some("ti"), 170, Some(&format!("{w}/geo-slack-replier")), "claude", "working"),
        row(Some("tj"), 180, Some(&format!("{w}/local-web")), "codex", "idle"),
        row(Some("tk"), 190, Some(&format!("{w}/kooai")), "claude", "sleeping"),
        row(Some("tl"), 200, Some(&format!("{w}/kooai")), "claude", "idle"),
        row(Some("tm"), 210, Some(&format!("{w}/voice")), "claude", "idle"),
        row(Some("tn"), 220, Some(&format!("{w}/specai")), "codex", "working"),
        row(Some("to"), 230, Some(&format!("{w}/alphaletter")), "claude", "idle"),
        row(Some("tp"), 240, Some(&format!("{w}/finance")), "claude", "idle"),
    ]
}

fn shown(cands: &[Candidate]) -> Vec<String> {
    labels(cands).into_iter().map(|l| l.shown).collect()
}

#[test]
fn a_unique_base_is_its_own_name() {
    let names = shown(&fifteen());
    assert_eq!(names[0], "crm/claude");
    assert_eq!(names[1], "crm/codex");
    assert_eq!(names[6], ".claude/claude");
    assert_eq!(names[5], "tally/codex");
    assert_eq!(names[7], "geo-slack-replier/claude");
}

#[test]
fn b_two_claude_windows_in_one_checkout_both_take_their_address() {
    let names = shown(&fifteen());
    assert_eq!((names[3].as_str(), names[4].as_str()), ("tally/claude#tc", "tally/claude#tf"));
    let x = vec![row(Some("t1"), 1, Some("/w/x"), "claude", "idle"), row(Some("t2"), 2, Some("/w/x"), "claude", "idle")];
    assert_eq!(shown(&x), ["x/claude#t1", "x/claude#t2"]);
}

#[test]
fn c_two_directories_of_one_name_share_the_base() {
    let x = vec![row(Some("t1"), 1, Some("/a/web"), "claude", "idle"), row(Some("t2"), 2, Some("/b/web"), "claude", "idle")];
    assert_eq!(shown(&x), ["web/claude#t1", "web/claude#t2"]);
}

#[test]
fn d_a_row_without_an_address_is_suffixed_by_its_supervisor() {
    let x = vec![row(None, 23394, Some("/w/x"), "codex", "idle"), row(Some("t2"), 2, Some("/w/x"), "codex", "idle")];
    assert_eq!(shown(&x), ["x/codex#p23395", "x/codex#t2"]);
}

#[test]
fn e_a_sleeping_row_still_shares_the_name() {
    let names = shown(&fifteen());
    assert_eq!((names[9].as_str(), names[10].as_str()), ("kooai/claude#tk", "kooai/claude#tl"));
}

#[test]
fn f_an_unknown_directory_is_always_suffixed() {
    let x = vec![row(Some("t9"), 9, None, "claude", "idle")];
    assert_eq!(shown(&x), ["?/claude#t9"]);
}

#[test]
fn g_the_checkout_is_cut_at_the_last_slash_and_may_hold_a_hash() {
    let want = Parsed { checkout: "a#b".into(), provider: "codex".into(), suffix: Some("tc".into()) };
    assert_eq!(parse("a#b/codex#tc"), Some(want));
    assert_eq!(parse("a/b/c/claude").map(|p| p.checkout), Some("a/b/c".into()));
    for bad in ["t7", "bad", "/claude", "crm/", "crm/claude#", ""] {
        assert!(!label::valid(bad), "{bad}");
    }
    assert!(label::valid("crm/claude") && label::valid("tally/claude#tc") && label::valid("x/codex#p9"));
}

#[test]
fn a_name_of_the_other_provider_is_a_mismatch() {
    let out = match_label(&fifteen(), "crm/codex", Some("claude"));
    assert_eq!((out.kind, out.indices), (Kind::ProviderMismatch, vec![1]));
    assert_eq!(match_label(&fifteen(), "crm/claude", Some("claude")).indices, vec![0]);
    assert_eq!(match_label(&fifteen(), "crm/claude", Some("claude")).kind, Kind::One);
}

#[test]
fn a_shared_base_is_ambiguous_with_every_row() {
    let out = match_label(&fifteen(), "tally/claude", Some("claude"));
    assert_eq!((out.kind, out.indices), (Kind::Ambiguous, vec![3, 4]));
}

#[test]
fn a_suffix_names_its_row() {
    let out = match_label(&fifteen(), "tally/claude#tc", Some("claude"));
    assert_eq!((out.kind, out.indices), (Kind::One, vec![3]));
    assert_eq!(match_label(&fifteen(), "bigdata/codex#p121", None).indices, vec![2]);
}

#[test]
fn a_suffix_on_another_base_finds_nothing() {
    assert_eq!(match_label(&fifteen(), "crm/claude#tc", Some("claude")).kind, Kind::NotFound);
    assert_eq!(match_label(&fifteen(), "tally/codex#tc", None).kind, Kind::NotFound);
}

/// P2-100218: a bare name two windows share is ambiguous even when one of them sleeps; the sleeping
/// row is listed with its state, and the awake one is reachable by its `#<address>` name.
#[test]
fn a_sleeping_neighbour_makes_a_bare_name_ambiguous() {
    let out = match_label(&fifteen(), "kooai/claude", Some("claude"));
    assert_eq!((out.kind, out.indices.clone()), (Kind::Ambiguous, vec![9, 10]));
    let said = refusal::from_outcome(Subject::Label("kooai/claude"), Surface::Type, Some("claude"), &fifteen(), &out);
    assert_eq!((said.kind, said.exit_code), (ErrorKind::AmbiguousTarget, 8));
    assert!(said.message.contains("kooai/claude#tk (tk, pid 190, sleeping)"), "{}", said.message);
    assert!(said.message.contains("kooai/claude#tl (tl, pid 200, idle)"), "{}", said.message);
    let awake = match_label(&fifteen(), "kooai/claude#tl", Some("claude"));
    assert_eq!((awake.kind, awake.indices), (Kind::One, vec![10]));
    let asleep = match_label(&fifteen(), "kooai/claude#tk", Some("claude"));
    assert_eq!(asleep.kind, Kind::Asleep);
}

#[test]
fn names_keep_their_case_and_an_unknown_directory_has_no_base() {
    assert_eq!(match_label(&fifteen(), "Crm/claude", Some("claude")).kind, Kind::NotFound);
    let x = vec![row(Some("t9"), 9, None, "claude", "idle")];
    assert_eq!(match_label(&x, "?/claude", None).kind, Kind::NotFound);
    assert_eq!(match_label(&x, "?/claude#t9", None).kind, Kind::One);
}

fn said(kind: Kind, text: &str, wanted: Option<&str>, indices: &[usize], surface: Surface) -> Refusal {
    let o = tally_session_send::resolve::Outcome { kind, indices: indices.to_vec() };
    refusal::from_outcome(Subject::Label(text), surface, wanted, &fifteen(), &o)
}

#[test]
fn refusals_list_the_rows_and_say_nothing_was_queued() {
    let amb = said(Kind::Ambiguous, "tally/claude", Some("claude"), &[3, 4], Surface::Type).message;
    assert!(amb.contains("tally/claude#tc (tc, pid 130, working)") && amb.contains("tally/claude#tf (tf, pid 140, idle)"));
    assert!(amb.contains("nothing was queued") && amb.contains("--target <address>"));
    let none = said(Kind::NotFound, "nope/claude", None, &[], Surface::Type);
    assert_eq!((none.kind, none.exit_code), (ErrorKind::NotFound, 3));
    assert_eq!(
        none.message,
        "No supervised window is named nope/claude. Nothing was queued. Run tally session list and copy the \
         window's REACH selector. Window names use <checkout>/<provider>, with #<address> added when a name is shared."
    );
    assert!(said(Kind::NotFound, "nope/claude", None, &[], Surface::Message).message.contains("Nothing was sent."));
}

/// Failure sample (1): `tally message claude --target 'crm/codex#tc'` landing on a Codex window points at `tally message codex`.
#[test]
fn a_message_that_lands_on_a_codex_window_points_at_tally_message_codex() {
    let m = said(Kind::ProviderMismatch, "crm/codex#te", Some("claude"), &[1], Surface::Message);
    assert_eq!((m.kind, m.exit_code), (ErrorKind::ProviderMismatch, 3));
    assert_eq!(
        m.message,
        "crm/codex#te identifies a Codex window. tally message claude sends to Claude windows. Nothing was sent. To \
         reach this window, run tally session list and use its REACH selector with tally message codex \"<text>\"."
    );
    let t = said(Kind::ProviderMismatch, "crm/claude", Some("codex"), &[0], Surface::Type).message;
    assert!(t.starts_with("crm/claude identifies a Claude window. tally type codex types into Codex windows. Nothing was queued."), "{t}");
    assert!(t.ends_with("with tally type claude \"<text>\"."), "{t}");
}

/// Failure sample (2): a value that is neither an address nor a name says why (`t0` has a leading zero, `tx` is valid).
#[test]
fn an_invalid_target_value_says_why_and_a_valid_one_does_not() {
    for bad in ["", "t", "t0", "zz", "T7", "crm/", "/claude", "crm/claude#"] {
        let r = refusal::target_problem(bad).unwrap_or_else(|| panic!("{bad:?} should be refused"));
        assert_eq!((r.kind, r.exit_code), (ErrorKind::Usage, 2), "{bad:?}");
        assert!(r.message.starts_with(&format!("Invalid --target value {bad}. Use a short address such as t7")), "{}", r.message);
        assert!(r.message.ends_with("Run tally session list to see the available selectors."));
    }
    for good in ["t7", "tx", "t9x", "crm/claude", "crm/claude#tc", "x/codex#p121"] {
        assert!(refusal::target_problem(good).is_none(), "{good}");
    }
    assert!(refusal::target_problem("a\u{1b}[31mb").unwrap().message.contains("a\\u{1b}[31mb"));
}

#[test]
fn an_address_nobody_holds_is_not_found_with_the_next_step() {
    let o = tally_session_send::resolve::Outcome { kind: Kind::NotFound, indices: vec![] };
    let r = refusal::from_outcome(Subject::Address("t9x"), Surface::Type, None, &fifteen(), &o);
    assert_eq!((r.kind, r.exit_code), (ErrorKind::NotFound, 3));
    assert_eq!(
        r.message,
        "No supervised window has the address t9x. Nothing was queued. Run tally session list to find its current name and address."
    );
}

// The seven `--project <name>` cases of tests/supervisor/sessionsendverbchecks.swift, moved with the rule.
#[test]
fn project_names_match_the_last_component_exactly() {
    let (trunk, line, elsewhere) = ("/Users/a/workspace/repo", "/Users/a/workspace/repo-feature", "/Users/a/archive/repo");
    let mixed = vec![
        row(None, 70324, Some(trunk), "claude", "idle"),
        row(None, 98743, Some(trunk), "codex", "working"),
        row(None, 53487, Some(line), "claude", "blocked"),
    ];
    let mut twinned = mixed.clone();
    twinned.push(row(None, 44100, Some(elsewhere), "claude", "idle"));
    assert_eq!(match_project_name(&mixed, "repo-feature"), NameMatch::Directory(line.into()));
    assert_eq!(match_project_name(&mixed, "repo"), NameMatch::Directory(trunk.into()));
    assert_eq!(match_project_name(&mixed, "nowhere"), NameMatch::NoDirectory);
    for near in ["rep", "repo-", "Repo"] {
        assert_eq!(match_project_name(&mixed, near), NameMatch::NoDirectory, "{near}");
    }
    assert_eq!(match_project_name(&twinned, "repo"), NameMatch::Several(vec![elsewhere.into(), trunk.into()]));
}
