use tally_session_send::refusal::{self, Subject, Surface};
use tally_session_send::resolve::{Candidate, Kind, NameMatch, Outcome, ResolveRefusal};
use tally_session_send::result::ErrorKind;

fn row(address: Option<&str>, pid: Option<u32>, dir: &str, provider: &str, state: &str) -> Candidate {
    Candidate {
        address: address.map(Into::into),
        pid,
        supervisor_pid: pid.map(|p| p + 1),
        directory: Some(dir.into()),
        provider: Some(provider.into()),
        state: Some(state.into()),
        ..Default::default()
    }
}

fn mixed() -> Vec<Candidate> {
    vec![
        row(Some("t1"), Some(70324), "/w/repo", "claude", "idle"),
        row(Some("t2"), Some(98743), "/w/repo", "codex", "working"),
        row(None, None, "/w/pidless", "claude", "idle"),
    ]
}

fn outcome(kind: Kind, indices: &[usize]) -> Outcome {
    Outcome { kind, indices: indices.to_vec() }
}

/// An address names a window of the other provider: both verbs get the way out that exists for them.
#[test]
fn an_address_on_the_other_provider_points_at_the_verb_that_reaches_it() {
    let m = refusal::from_outcome(Subject::Address("t2"), Surface::Message, Some("claude"), &mixed(), &outcome(Kind::ProviderMismatch, &[1]));
    assert_eq!((m.kind, m.exit_code), (ErrorKind::ProviderMismatch, 3));
    assert!(m.message.starts_with("t2 identifies a Codex window. tally message claude sends to Claude windows. Nothing was sent."), "{}", m.message);
    assert!(m.message.ends_with("with tally message codex \"<text>\"."), "{}", m.message);
    let t = refusal::from_outcome(Subject::Address("t1"), Surface::Message, Some("codex"), &mixed(), &outcome(Kind::ProviderMismatch, &[0]));
    assert!(t.message.ends_with("with tally message claude \"<text>\"."), "{}", t.message);
    let s = refusal::from_outcome(Subject::Session("98744"), Surface::Type, Some("claude"), &mixed(), &outcome(Kind::ProviderMismatch, &[1]));
    assert!(s.message.starts_with("session 98744 identifies a Codex window. tally type claude types into Claude windows."), "{}", s.message);
}

#[test]
fn a_stale_window_and_one_that_cannot_pin_say_nothing_moved() {
    let stale = refusal::from_resolve(&ResolveRefusal::Stale("binding", 0), Subject::Address("t1"), Surface::Type, None, true, None, &mixed());
    assert_eq!((stale.kind, stale.exit_code), (ErrorKind::StaleTarget, 4));
    assert_eq!(stale.message, "stale: the window at t1 changed since it was listed (binding), so nothing was queued and nothing was sent anywhere else");
    let looked = refusal::from_resolve(&ResolveRefusal::Stale("binding", 0), Subject::Address("t1"), Surface::Type, None, false, None, &mixed());
    assert!(looked.message.ends_with("so nothing was read from it"), "{}", looked.message);
    let acting = refusal::from_resolve(&ResolveRefusal::Stale("window", 0), Subject::Label("repo/claude"), Surface::Type, None, true, Some("pressed"), &mixed());
    assert!(acting.message.ends_with("so nothing was pressed"), "{}", acting.message);
    let old = refusal::from_resolve(&ResolveRefusal::Unsupported(0), Subject::Address("t1"), Surface::Message, None, true, None, &mixed());
    assert_eq!(old.kind, ErrorKind::UnsupportedTransport);
    assert!(old.message.contains("predates pinned sends") && old.message.contains("so nothing was sent"), "{}", old.message);
}

#[test]
fn a_directory_refusal_names_the_candidates_and_the_way_out() {
    let amb = refusal::from_outcome(Subject::Directory("/w/repo"), Surface::Type, None, &mixed(), &outcome(Kind::Ambiguous, &[0, 1]));
    assert_eq!((amb.kind, amb.exit_code), (ErrorKind::AmbiguousTarget, 8));
    assert!(amb.message.contains("2 supervised sessions are running in /w/repo"), "{}", amb.message);
    assert!(amb.message.contains("t1, pid 70324 (claude, idle), t2, pid 98743 (codex, working)"), "{}", amb.message);
    assert!(amb.message.contains("--target <address> or --session <pid>, or narrow it with --provider claude|codex"), "{}", amb.message);
    let named = refusal::from_outcome(Subject::Directory("/w/repo"), Surface::Type, Some("claude"), &mixed(), &outcome(Kind::Ambiguous, &[0, 1]));
    assert!(!named.message.contains("--provider"), "a provider already named is not offered again: {}", named.message);
    let none = refusal::from_outcome(Subject::Directory("/w/nowhere"), Surface::Type, None, &mixed(), &outcome(Kind::NotFound, &[]));
    assert_eq!(none.kind, ErrorKind::NotFound);
    assert!(none.message.starts_with("no supervised session was launched in /w/nowhere, so nothing there could be typed into and nothing was queued. `tally session list`"), "{}", none.message);
    let stuck = refusal::from_outcome(Subject::Directory("/w/pidless"), Surface::Type, None, &mixed(), &outcome(Kind::Unaddressable, &[2]));
    assert_eq!(stuck.kind, ErrorKind::TargetUnavailable);
    assert!(stuck.message.contains("1 supervised session in /w/pidless publish no provider pid"), "{}", stuck.message);
}

#[test]
fn a_project_name_that_names_no_directory_or_several_is_refused() {
    let unknown = refusal::project_name(Surface::Type, "nowhere", &NameMatch::NoDirectory, &mixed()).unwrap();
    assert_eq!(unknown.kind, ErrorKind::NotFound);
    assert!(unknown.message.contains("no supervised session is running in a directory called nowhere"), "{}", unknown.message);
    let several = refusal::project_name(Surface::Type, "repo", &NameMatch::Several(vec!["/a/repo".into(), "/w/repo".into()]), &mixed()).unwrap();
    assert_eq!((several.kind, several.exit_code), (ErrorKind::AmbiguousTarget, 8));
    assert!(several.message.contains("2 directories are called repo"), "{}", several.message);
    assert!(refusal::project_name(Surface::Type, "repo", &NameMatch::Directory("/w/repo".into()), &mixed()).is_none());
}

#[test]
fn the_pid_and_native_sentences_are_the_crates() {
    use refusal::SessionSelector::*;
    assert!(refusal::session_selector(NotRunning, "412", &[]).starts_with("no supervisor is running as pid 412."));
    assert!(refusal::session_selector(NotSupervised, "412", &[]).contains("not a session this machine supervises"));
    assert!(refusal::session_selector(Several, "", &["1".into(), "2".into()]).starts_with("2 supervised sessions are running in this directory"));
    assert_eq!(
        refusal::native_address_missing("70324", refusal::NativeMissing::Socket),
        "Session 70324 has no verified Claude native socket. Nothing was sent. Run tally session list to see the window's state."
    );
}

#[test]
fn a_window_found_to_be_the_other_provider_is_a_provider_mismatch_refusal_in_exit_3() {
    let r = refusal::provider_mismatch_refusal(Surface::Message, "session 98743", "codex", "claude").unwrap();
    assert_eq!((r.kind, r.exit_code), (ErrorKind::ProviderMismatch, 3));
    assert_eq!(
        r.message,
        "session 98743 identifies a Codex window. tally message claude sends to Claude windows. Nothing was sent. To reach this window, run tally session list and use its REACH selector with tally message codex \"<text>\"."
    );
    assert!(refusal::provider_mismatch_refusal(Surface::Message, "session 98743", "claude", "claude").is_none());
}
