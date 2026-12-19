use tally_session_send::resolve::{match_directory, match_target, Candidate, Kind};

fn win(address: &str, pid: Option<u32>, dir: &str, provider: &str, state: &str) -> Candidate {
    Candidate {
        address: Some(address.into()),
        pid,
        supervisor_pid: pid.map(|p| p + 1),
        directory: Some(dir.into()),
        provider: Some(provider.into()),
        state: Some(state.into()),
        ..Default::default()
    }
}

/// The failure sample: two Claude windows in one checkout.
fn two_in_one_checkout() -> Vec<Candidate> {
    vec![win("t7", Some(100), "/work/repo", "claude", "idle"), win("t8", Some(200), "/work/repo", "claude", "working")]
}

#[test]
fn two_windows_in_one_checkout_are_ambiguous_and_nothing_is_picked() {
    let out = match_directory(&two_in_one_checkout(), "/work/repo", Some("claude"));
    assert_eq!(out.kind, Kind::Ambiguous);
    assert_eq!(out.indices, vec![0, 1]);
}

#[test]
fn each_address_names_only_its_own_window() {
    let cands = two_in_one_checkout();
    for (address, index) in [("t7", 0), ("t8", 1)] {
        let out = match_target(&cands, address, Some("claude"));
        assert_eq!((out.kind, out.indices), (Kind::One, vec![index]));
    }
    assert_eq!(match_target(&cands, "t9", Some("claude")).kind, Kind::NotFound);
}

#[test]
fn not_found_and_ambiguous_are_different_answers() {
    let cands = two_in_one_checkout();
    assert_eq!(match_directory(&cands, "/work/other", None).kind, Kind::NotFound);
    assert_ne!(match_directory(&cands, "/work/other", None).kind, match_directory(&cands, "/work/repo", None).kind);
}

#[test]
fn a_window_of_the_other_provider_is_refused_by_address() {
    let mut cands = two_in_one_checkout();
    cands.push(win("t9", Some(300), "/work/repo", "codex", "idle"));
    assert_eq!(match_target(&cands, "t9", Some("claude")).kind, Kind::ProviderMismatch);
    // Narrowing the directory by provider leaves the Codex window alone and the Claude pair ambiguous.
    assert_eq!(match_directory(&cands, "/work/repo", Some("codex")).kind, Kind::One);
    assert_eq!(match_directory(&cands, "/work/repo", None).kind, Kind::Ambiguous);
}

#[test]
fn a_sleeping_neighbour_does_not_make_a_live_window_ambiguous_but_an_exact_hit_is_refused() {
    let cands = vec![win("t1", None, "/work/repo", "claude", "sleeping"), win("t2", Some(10), "/work/repo", "claude", "idle")];
    let out = match_directory(&cands, "/work/repo", None);
    assert_eq!((out.kind, out.indices), (Kind::One, vec![1]));
    let exact = match_target(&cands, "t1", Some("claude"));
    assert_eq!((exact.kind, exact.indices), (Kind::Asleep, vec![0]));
    assert_eq!(match_directory(&cands[..1], "/work/repo", None).kind, Kind::Asleep);
}

#[test]
fn a_window_without_a_pid_still_counts_toward_ambiguity() {
    let cands = vec![win("t1", None, "/work/repo", "claude", "idle"), win("t2", Some(10), "/work/repo", "claude", "idle")];
    assert_eq!(match_directory(&cands, "/work/repo", None).kind, Kind::Ambiguous);
    assert_eq!(match_directory(&cands[..1], "/work/repo", None).kind, Kind::Unaddressable);
}

#[test]
fn no_window_of_the_provider_lists_what_is_there() {
    let cands = vec![win("t1", Some(10), "/work/repo", "codex", "idle")];
    let out = match_directory(&cands, "/work/repo", Some("claude"));
    assert_eq!((out.kind, out.indices), (Kind::NoneOfProvider, vec![0]));
}

#[test]
fn a_duplicated_address_is_refused_rather_than_resolved() {
    let cands = vec![win("t1", Some(10), "/a", "claude", "idle"), win("t1", Some(20), "/b", "claude", "idle")];
    assert_eq!(match_target(&cands, "t1", None).kind, Kind::Ambiguous);
}

fn row(address: &str, dir: &str, provider: &str) -> Candidate {
    win(address, Some(10), dir, provider, "idle")
}

#[test]
fn a_bare_name_is_one_directory_however_many_windows_are_in_it() {
    use tally_session_send::refusal::Surface;
    use tally_session_send::resolve::{project_directory, ProjectDirectory};
    let cands = vec![row("t1", "/w/repo", "claude"), row("t2", "/w/repo", "codex"), row("t3", "/w/repo-feature", "claude")];
    assert_eq!(project_directory(&cands, "repo", Surface::Type), ProjectDirectory::Directory("/w/repo".into()));
    assert_eq!(project_directory(&cands, "repo-feature", Surface::Type), ProjectDirectory::Directory("/w/repo-feature".into()));
}

#[test]
fn two_directories_of_one_name_list_their_rows_in_roster_order() {
    use tally_session_send::refusal::Surface;
    use tally_session_send::resolve::{project_directory, ProjectDirectory};
    use tally_session_send::result::ErrorKind;
    let cands = vec![row("t1", "/w/repo", "claude"), row("t2", "/w/other", "claude"), row("t3", "/a/repo", "codex"), row("t4", "/w/repo", "codex")];
    let ProjectDirectory::Refused { refusal, indices } = project_directory(&cands, "repo", Surface::Type) else { panic!("a name two directories answer to was not refused") };
    assert_eq!(indices, vec![0, 2, 3], "roster order, not the sorted order the sentence uses");
    assert_eq!(refusal.kind, ErrorKind::AmbiguousTarget);
    assert!(refusal.message.starts_with("2 directories are called repo and a session is running in each"), "{}", refusal.message);
    assert!(refusal.message.contains("/a/repo (t3, pid 10 (codex, idle)"), "{}", refusal.message);
}

#[test]
fn a_name_nothing_answers_to_lists_nothing_and_matches_exactly() {
    use tally_session_send::refusal::Surface;
    use tally_session_send::resolve::{project_directory, ProjectDirectory};
    use tally_session_send::result::ErrorKind;
    let cands = vec![row("t1", "/w/repo", "claude")];
    for name in ["nowhere", "rep", "repo-", "Repo"] {
        let ProjectDirectory::Refused { refusal, indices } = project_directory(&cands, name, Surface::Message) else { panic!("{name} named a directory") };
        assert_eq!((indices, refusal.kind), (vec![], ErrorKind::NotFound), "{name}");
        assert!(refusal.message.contains(&format!("directory called {name}, so nothing was sent")), "{}", refusal.message);
    }
}

#[test]
fn a_target_is_a_name_when_written_as_one_and_an_address_otherwise() {
    use tally_session_send::resolve::{named_selector, Selector};
    assert!(matches!(named_selector("crm/claude"), Selector::Label("crm/claude")));
    assert!(matches!(named_selector("crm/claude#tc"), Selector::Label(_)));
    assert!(matches!(named_selector("t7"), Selector::Target("t7")));
    assert!(matches!(named_selector("crm/"), Selector::Target(_)), "an empty part is no name");
}

#[test]
fn only_a_directory_that_names_nothing_lists_no_rows() {
    use tally_session_send::refusal::{lists_rows, Subject};
    use tally_session_send::result::ErrorKind;
    assert!(!lists_rows(Subject::Directory("/w"), ErrorKind::NotFound));
    assert!(lists_rows(Subject::Directory("/w"), ErrorKind::AmbiguousTarget));
    assert!(lists_rows(Subject::Directory("/w"), ErrorKind::StaleTarget));
    for subject in [Subject::Address("t1"), Subject::Label("a/claude"), Subject::Session("5")] {
        assert!(lists_rows(subject, ErrorKind::NotFound));
    }
}
