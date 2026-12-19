//! Codex launch argv reader (src/codex/launch_args.rs). Expected values are literals written from the
//! plan's K3/K4 tables and from codex's clap spellings, not computed by the parser under test.
use claude_state::codex::launch_args::{parse, LaunchArgs, Profile};

fn run(words: &[&str]) -> LaunchArgs {
    parse(&words.iter().map(|w| w.to_string()).collect::<Vec<_>>())
}

fn named(name: &str) -> Profile {
    Profile::Named(name.to_string())
}

fn pair(key: &str, value: &str) -> (String, String) {
    (key.to_string(), value.to_string())
}

const ID: &str = "019e0000-0000-7000-8000-000000000001";

/// K3: every spelling of the profile option, at the top and after `resume <uuid>`.
#[test]
fn profile_in_every_spelling_top_level_and_after_resume() {
    let spellings: [&[&str]; 5] = [&["-p", "work"], &["--profile", "work"], &["--profile=work"], &["-pwork"], &["-p=work"]];
    for spelling in spellings {
        assert_eq!(run(spelling).profile, named("work"), "top level {spelling:?}");
        let mut after = vec!["resume", ID];
        after.extend_from_slice(spelling);
        assert_eq!(run(&after).profile, named("work"), "after resume {after:?}");
        assert!(run(&after).permission_typed, "a profile is a permission choice {after:?}");
    }
}

#[test]
fn profile_after_a_bare_delimiter_is_a_literal_not_a_profile() {
    let launch = run(&["resume", ID, "--", "-pwork"]);
    assert_eq!(launch.profile, Profile::Absent);
    assert!(!launch.permission_typed);
    assert_eq!(launch.positionals, vec!["resume", ID, "-pwork"]);
    assert_eq!(launch.positionals_before_delimiter, 2);
    assert!(launch.delimited);
}

#[test]
fn profile_present_without_a_readable_name_is_invalid() {
    assert_eq!(run(&["-p", "--last"]).profile, Profile::Invalid);
    assert_eq!(run(&["-p="]).profile, Profile::Invalid);
    assert_eq!(run(&["--profile="]).profile, Profile::Invalid);
    assert_eq!(run(&["resume", ID, "-p"]).profile, Profile::Invalid);
    assert!(run(&["-p", "--last"]).unknown_option);
}

/// K4: the model option in every spelling.
#[test]
fn model_in_every_spelling() {
    let spellings: [&[&str]; 5] = [&["-mX"], &["-m=X"], &["-m", "X"], &["--model=X"], &["--model", "X"]];
    for spelling in spellings {
        let launch = run(spelling);
        assert!(launch.model_named, "{spelling:?}");
        assert_eq!(launch.model.as_deref(), Some("X"), "{spelling:?}");
    }
}

#[test]
fn dangling_model_is_named_without_a_value() {
    let launch = run(&["-m"]);
    assert!(launch.model_named);
    assert_eq!(launch.model, None);
    // A following flag is not the model; it is read on its own.
    let launch = run(&["-m", "--search"]);
    assert!(launch.model_named);
    assert_eq!(launch.model, None);
    assert!(launch.unknown_option);
}

/// K4: the config override in every spelling gives exactly one pair.
#[test]
fn config_override_in_every_spelling() {
    let spellings: [&[&str]; 5] = [&["-c", "k=v"], &["-ck=v"], &["-c=k=v"], &["--config", "k=v"], &["--config=k=v"]];
    for spelling in spellings {
        assert_eq!(run(spelling).overrides, vec![pair("k", "v")], "{spelling:?}");
    }
}

#[test]
fn config_override_reads_toml_quotes_and_spaces() {
    let launch = run(&["-c", " model = \"gpt-x\" ", "-c", "k='v'"]);
    assert_eq!(launch.overrides, vec![pair("model", "gpt-x"), pair("k", "v")]);
    assert!(run(&["-c", "no_equals"]).overrides.is_empty());
}

#[test]
fn model_flag_outranks_the_last_override() {
    assert_eq!(run(&["-c", "model=a", "-c", "model=b", "-mX"]).model.as_deref(), Some("X"));
    let without_flag = run(&["-c", "model=a", "-c", "model=b"]);
    assert_eq!(without_flag.model.as_deref(), Some("b"));
    assert!(without_flag.model_named);
    let empty = run(&["-c", "model="]);
    assert!(empty.model_named);
    assert_eq!(empty.model, None);
}

#[test]
fn consumed_values_and_literals_never_read_as_flags() {
    // A value that merely contains a flag-looking string stays a value.
    let launch = run(&["-c", "note=-pwork"]);
    assert_eq!(launch.profile, Profile::Absent);
    assert_eq!(launch.overrides, vec![pair("note", "-pwork")]);
    // After `--` nothing is an option.
    let launch = run(&["--", "-mX"]);
    assert!(!launch.model_named);
    assert_eq!(launch.positionals, vec!["-mX"]);
    // A separated config value that looks like a flag is still the config value.
    let launch = run(&["-c", "-C/absent"]);
    assert_eq!((launch.working_dir, launch.overrides.len(), launch.unknown_option), (None, 0, false));
    // The working root is not a config override.
    let launch = run(&["-C", "/work/sub"]);
    assert!(launch.overrides.is_empty());
    assert_eq!(launch.working_dir.as_deref(), Some("/work/sub"));
    assert_eq!(run(&["--cd=/a", "-C=/b"]).working_dir.as_deref(), Some("/b"));
    assert_eq!(run(&["-C/c"]).working_dir.as_deref(), Some("/c"));
}

/// K4: a profile or `-sread-only` is a permission already said, as is a sandbox/approval override.
#[test]
fn permission_typed_in_every_spelling() {
    for spelling in [
        &["-s", "read-only"][..], &["-sread-only"], &["--sandbox=read-only"], &["-a", "never"], &["--ask-for-approval", "never"],
        &["-p", "work"], &["--yolo"], &["--dangerously-bypass-approvals-and-sandbox"], &["--approve-for-me"],
        &["-c", "sandbox_mode=read-only"], &["-csandbox_mode=read-only"], &["--config=approval_policy=never"],
    ] {
        assert!(run(spelling).permission_typed, "{spelling:?}");
    }
    for spelling in [&["-C", "/work"][..], &["--add-dir", "/x"], &["-mX"], &["-c", "model=a"], &["--search"]] {
        assert!(!run(spelling).permission_typed, "{spelling:?}");
    }
}

#[test]
fn first_positional_skips_option_values_and_the_variadic_image() {
    assert_eq!(run(&["--add-dir", "/tmp"]).first_positional, None);
    assert_eq!(run(&["-m", "gpt-x", "review"]).first_positional.as_deref(), Some("review"));
    assert_eq!(run(&["-i", "/tmp/a.png", "review"]).first_positional, None);
    assert_eq!(run(&["-i", "/tmp/a.png", "/tmp/b.png", "review"]).first_positional, None);
    assert_eq!(run(&["-i", "/tmp/a.png", "-", "doctor"]).first_positional, None);
    assert_eq!(run(&["-i", "/tmp/a.png", "-s", "read-only", "doctor"]).first_positional.as_deref(), Some("doctor"));
    assert_eq!(run(&["-i/tmp/a.png", "doctor"]).first_positional.as_deref(), Some("doctor"));
    assert_eq!(run(&["--image=/tmp/a.png", "doctor"]).first_positional.as_deref(), Some("doctor"));
    assert_eq!(run(&["-"]).first_positional.as_deref(), Some("-"));
    assert!(run(&["-i", "a.png"]).image_or_remote);
    assert!(run(&["--remote", "ws://x"]).image_or_remote);
}

#[test]
fn unknown_options_and_dangling_values_are_flagged() {
    assert!(!run(&["--no-alt-screen", "--search", "--oss", "--yolo", "-m", "x", "resume", ID]).unknown_option);
    assert!(run(&["--full-auto"]).unknown_option);
    assert!(run(&["-h"]).unknown_option);
    assert!(run(&["resume", ID, "-c"]).unknown_option);
}
