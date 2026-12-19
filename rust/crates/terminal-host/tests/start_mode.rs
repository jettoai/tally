//! The one reading of a launch's start mode (jettoai/tally#30). Expected values are written out by
//! hand from Claude Code's own argument grammar (commander: `--resume [value]`, `--continue`, a bare
//! `--` ends the options), not computed by the code under test.

use tally_terminal_host::start_mode::{self as sm, Arity, StartMode};

const ID: &str = "11111111-2222-3333-4444-555555555555";

fn w(s: &[&str]) -> Vec<String> {
    s.iter().map(|x| x.to_string()).collect()
}

#[test]
fn a_bare_resume_is_a_picker_and_its_next_flag_is_never_its_value() {
    let eq = format!("--resume={ID}");
    // (args, every value in typed order, the last one is bare, the value that counts)
    for (args, values, bare, chosen) in [
        (w(&["--resume"]), w(&[]), true, None),
        (w(&["--resume", "--model", "sonnet"]), w(&[]), true, None),
        (w(&["-r", "--effort", "high"]), w(&[]), true, None),
        (w(&["--model", "sonnet", "--resume"]), w(&[]), true, None),
        (w(&["--resume", "--", "--name", "x"]), w(&[]), true, None),
        (w(&["--", "--resume", ID]), w(&[]), false, None),
        (w(&["--resume", ID]), w(&[ID]), false, Some(ID)),
        (w(&["-r", "fix it"]), w(&["fix it"]), false, Some("fix it")),
        (w(&[eq.as_str()]), w(&[ID]), false, Some(ID)),
        (w(&["--resume="]), w(&[]), false, None),
        (w(&["--resume=", "--model", "x"]), w(&[]), false, None),
        (w(&["--resume", "--model", "sonnet", "-r", ID]), w(&[ID]), false, Some(ID)),
        // The CLI keeps the LAST occurrence (commander 11.1.0, probed): whichever spelling it used.
        (w(&["-r", "a", "--resume", "b"]), w(&["a", "b"]), false, Some("b")),
        (w(&["--resume", "a", "-r", "b"]), w(&["a", "b"]), false, Some("b")),
        (w(&["--resume=A", "--resume", "B"]), w(&["A", "B"]), false, Some("B")),
        (w(&["--resume=A", "-r", "--model", "sonnet"]), w(&["A"]), true, None),
        (w(&["--resume", "A", "--resume"]), w(&["A"]), true, None),
        // A word that is another option's required value is not a start flag.
        (w(&["--name", "--resume=B"]), w(&[]), false, None),
        (w(&["--name", "--resume", "B"]), w(&[]), false, None),
        (w(&["--name", "x", "--resume", "B"]), w(&["B"]), false, Some("B")),
        (w(&["--add-dir", "one", "two", "--resume", "B"]), w(&["B"]), false, Some("B")),
        (w(&["--resume=-- first failed deploy"]), w(&["-- first failed deploy"]), false, Some("-- first failed deploy")),
    ] {
        let s = sm::selectors(&args);
        assert_eq!((s.values, s.bare, s.chosen.as_deref()), (values, bare, chosen), "{args:?}");
    }
}

#[test]
fn each_start_mode_has_one_reading() {
    let rows: Vec<(Vec<String>, StartMode)> = vec![
        (w(&[]), StartMode::Fresh),
        (w(&["--model", "sonnet"]), StartMode::Fresh),
        (w(&["--resume"]), StartMode::Picker),
        (w(&["-r", "--model", "sonnet"]), StartMode::Picker),
        (w(&["--resume", ID]), StartMode::ById(ID.into())),
        (w(&["--resume", "fix the bug"]), StartMode::Search("fix the bug".into())),
        // A single word is a NAME even though it is a safe file name (`--resume daily`), and an id
        // that is almost a uuid is a name too: only the full 8-4-4-4-12 hex form names a file.
        (w(&["--resume", "daily"]), StartMode::Search("daily".into())),
        (w(&["--resume", "abc-123"]), StartMode::Search("abc-123".into())),
        (w(&["--resume", "11111111-2222-3333-4444-55555555555g"]), StartMode::Search("11111111-2222-3333-4444-55555555555g".into())),
        (w(&["--resume", "11111111-2222-3333-4444-5555555555"]), StartMode::Search("11111111-2222-3333-4444-5555555555".into())),
        (w(&["--resume", "AAAAAAAA-bbbb-CCCC-dddd-EEEEEEEEEEEE"]), StartMode::ById("AAAAAAAA-bbbb-CCCC-dddd-EEEEEEEEEEEE".into())),
        (w(&["-c"]), StartMode::Continue),
        (w(&["--continue", "--model", "x"]), StartMode::Continue),
        (w(&["--resume", ID, "--fork-session"]), StartMode::Fork),
        (w(&["--continue", "--fork-session"]), StartMode::Fork),
        (w(&["--fork-session"]), StartMode::Fresh),
        (w(&["-p", "hi"]), StartMode::Print),
        (w(&["--resume", ID, "--print"]), StartMode::Print),
        // Past a bare `--` everything is the prompt.
        (w(&["--", "--resume", ID]), StartMode::Fresh),
        (w(&["--", "-p"]), StartMode::Fresh),
    ];
    for (args, mode) in rows {
        assert_eq!(sm::start_mode(&args), mode, "{args:?}");
    }
}

#[test]
fn a_relaunch_keeps_a_picker_nobody_chose_from_and_every_other_option() {
    // (launch args, located id, same account, expected) - the rows the Swift suite has always held.
    let rows: Vec<(Vec<String>, Option<&str>, bool, Vec<String>)> = vec![
        (w(&["--resume", "--model", "sonnet"]), Some("W"), true, w(&["--resume", "W", "--model", "sonnet"])),
        (w(&["--resume", "--model", "sonnet"]), Some("W"), false, w(&["--resume", "W", "--model", "sonnet"])),
        (w(&["--resume", "--model", "sonnet"]), None, true, w(&["--resume", "--model", "sonnet"])),
        (w(&["--resume", "--model", "sonnet"]), None, false, w(&["--resume", "--model", "sonnet"])),
        (w(&["-r", "--effort", "high"]), None, false, w(&["--resume", "--effort", "high"])),
        (w(&["--resume"]), None, false, w(&["--resume"])),
        (w(&["--model", "sonnet", "--resume"]), None, false, w(&["--resume", "--model", "sonnet"])),
        (w(&["--resume", "--model", "sonnet", "-r", ID]), None, false, w(&["--model", "sonnet"])),
        (w(&["--resume", "--", "--name", "x"]), None, false, w(&["--resume"])),
        (w(&["--resume", "--fork-session"]), None, false, w(&["--resume", "--fork-session"])),
        (w(&["--resume", ID, "--model", "x"]), None, true, w(&["--resume", ID, "--model", "x"])),
        (w(&["--resume", ID, "--model", "x"]), None, false, w(&["--model", "x"])),
        (w(&["--continue", "--model", "fable"]), None, true, w(&["--continue", "--model", "fable"])),
        (w(&["--continue", "--model", "fable"]), None, false, w(&["--model", "fable"])),
        (w(&["--continue", "--model", "fable"]), Some("abc"), true, w(&["--resume", "abc", "--model", "fable"])),
        (w(&["--model", "fable", "tj3"]), Some("abc"), true, w(&["--resume", "abc", "--model", "fable"])),
        (w(&["--", "run", "-c", "twice"]), None, false, w(&[])),
        (w(&["--resume", "p", "--fork-session", "--model", "x"]), Some("n"), false, w(&["--resume", "n", "--model", "x"])),
        // The CLI keeps the last `--resume`; another option's value is never one; a value that starts
        // with a dash stays inline, apart it would read as an option.
        (w(&["--resume=A", "--resume", "B"]), None, true, w(&["--resume", "B"])),
        (w(&["--resume=A", "-r", "--model", "sonnet"]), None, false, w(&["--resume", "--model", "sonnet"])),
        (w(&["--name", "--resume=B"]), None, true, w(&["--name", "--resume=B"])),
        (w(&["--name", "--resume=B"]), None, false, w(&["--name", "--resume=B"])),
        (w(&["--name", "--resume=B"]), Some("W"), false, w(&["--resume", "W", "--name", "--resume=B"])),
        (w(&["--resume=-- first failed deploy"]), None, true, w(&["--resume=-- first failed deploy"])),
        (w(&["--resume", "fix it", "--model", "x"]), None, true, w(&["--resume", "fix it", "--model", "x"])),
        (w(&["--resume=-- first failed deploy"]), Some("W"), true, w(&["--resume", "W"])),
        (w(&["--resume", "--model", "sonnet"]), Some("W"), true, w(&["--resume", "W", "--model", "sonnet"])),
        (w(&["--resume=A", "--resume", "B"]), None, false, w(&[])),
        (w(&["--resume=A", "--resume"]), None, false, w(&["--resume"])),
        (w(&["--add-dir", "x", "--resume", "B"]), None, true, w(&["--resume", "B", "--add-dir", "x"])),
    ];
    for (args, id, same, expect) in rows {
        assert_eq!(sm::relaunch_args(&args, id, same, false, false), expect, "{args:?} id {id:?} same {same}");
    }
    assert_eq!(sm::relaunch_args(&w(&["--continue", "--model", "x"]), Some("p"), false, true, false), w(&["--resume", "p", "--fork-session", "--model", "x"]));
    // An explicit empty window drops the picker too, on either account.
    assert_eq!(sm::relaunch_args(&w(&["--resume", "--model", "sonnet"]), None, false, false, true), w(&["--model", "sonnet"]));
    assert_eq!(sm::relaunch_args(&w(&["-r"]), None, true, false, true), w(&[]));
}

#[test]
fn the_initial_prompt_never_rides_a_relaunch_and_variadic_flags_keep_all_their_values() {
    assert_eq!(sm::without_positionals(&w(&["--model", "fable", "tj3"])), w(&["--model", "fable"]));
    assert_eq!(sm::without_positionals(&w(&["--add-dir", "one", "two", "prompt words"])), w(&["--add-dir", "one", "two", "prompt words"]), "a variadic flag takes every word up to the next flag");
    assert_eq!(sm::without_positionals(&w(&["--verbose", "ship it"])), w(&["--verbose"]));
    assert_eq!(sm::without_positionals(&w(&["--model=fable", "ship it"])), w(&["--model=fable"]));
    assert_eq!(sm::without_positionals(&w(&["--unknown-to-tally", "value"])), w(&["--unknown-to-tally", "value"]), "an unlisted flag keeps the word after it");
    let (options, positionals) = sm::split_positionals(&w(&["-", "--model", "x", "hello", "--", "tail"]));
    assert_eq!((options, positionals), (w(&["--model", "x"]), w(&["-", "hello"])));
}

#[test]
fn the_arity_table_answers_at_the_points_the_parse_reads_it() {
    for (flag, arity) in [
        ("--verbose", Arity::Zero),
        ("--continue", Arity::Zero),
        ("-p", Arity::Zero),
        ("--model", Arity::One),
        ("--effort", Arity::One),
        ("--add-dir", Arity::Variadic),
        ("--unknown-to-tally", Arity::One),
        ("--model=fable", Arity::Zero),
        ("--resume", Arity::Optional),
        ("-r", Arity::Optional),
    ] {
        assert_eq!(sm::arity(flag), arity, "{flag}");
    }
    let zero = sm::zero_value_flags();
    assert!(sm::VARIADIC_FLAGS.iter().all(|f| !zero.contains(f)), "no flag is claimed by two sets");
    assert!(sm::OPTIONAL_VALUE_FLAGS.iter().all(|f| !zero.contains(f) && !sm::VARIADIC_FLAGS.contains(f)));
}

#[test]
fn removing_a_hand_typed_start_flag_leaves_the_prompt_alone() {
    assert_eq!(sm::removing_hand_typed_session(&w(&["--resume", "p", "--model", "x"])), w(&["--model", "x"]));
    assert_eq!(sm::removing_hand_typed_session(&w(&["--resume", "--model", "x"])), w(&["--model", "x"]), "a bare resume takes no value");
    assert_eq!(sm::removing_hand_typed_session(&w(&["-c", "--resume=a", "-r", "b", "--verbose", "--", "-c"])), w(&["--verbose", "--", "-c"]));
    assert_eq!(sm::removing_flag_pairs(&w(&["--model", "a", "--effort", "b", "--", "--model", "c"]), &w(&["--model"])), w(&["--effort", "b", "--", "--model", "c"]));
    assert_eq!(sm::removing_flag_pairs(&w(&["--resume", "--model", "sonnet"]), &w(&["--resume", "-r"])), w(&["--model", "sonnet"]));
}

#[test]
fn print_fork_and_continue_count_only_where_a_flag_stands() {
    // (args, print, fork, continues, picked)
    for (args, print, fork, continues, picked) in [
        (w(&["-p", "hi"]), true, false, false, false),
        (w(&["--fork-session", "--resume", ID]), false, true, false, true),
        (w(&["-c"]), false, false, true, false),
        (w(&["--continue", "--fork-session"]), false, true, true, false),
        // Past a bare `--` the words are the prompt.
        (w(&["--", "-c", "--print", "--fork-session", "--resume", ID]), false, false, false, false),
        // Another option's required value is not a flag: `--name -p` names a session `-p`.
        (w(&["--name", "-p"]), false, false, false, false),
        (w(&["--model", "--fork-session"]), false, false, false, false),
        (w(&["--add-dir", "x", "-c"]), false, false, true, false),
        (w(&["--resume="]), false, false, false, true),
    ] {
        let s = sm::selectors(&args);
        assert_eq!((s.print, s.fork, s.continues, s.picked), (print, fork, continues, picked), "{args:?}");
    }
}

#[test]
fn settings_flags_are_found_the_way_start_flags_are() {
    let flag = |range: std::ops::Range<usize>, value: Option<&str>, joined| sm::SettingsFlag { range, value: value.map(String::from), joined };
    // (args, the flags found)
    for (args, want) in [
        (w(&[]), vec![]),
        (w(&["--settings", "a.json"]), vec![flag(0..2, Some("a.json"), false)]),
        (w(&["--model", "m", "--settings={\"a\":1}"]), vec![flag(2..3, Some("{\"a\":1}"), true)]),
        // the value of a required-value flag is its own, whatever it looks like
        (w(&["--name", "--settings", "x"]), vec![]),
        (w(&["--append-system-prompt", "--settings=p"]), vec![]),
        // past a bare `--` it is the prompt
        (w(&["--", "--settings", "x"]), vec![]),
        (w(&["--resume", "--settings", "x"]), vec![flag(1..3, Some("x"), false)]),
        // last word with no value, and two of them in typed order
        (w(&["--settings"]), vec![flag(0..1, None, false)]),
        (w(&["--settings", "a", "--settings=b"]), vec![flag(0..2, Some("a"), false), flag(2..3, Some("b"), true)]),
        // a value that is itself a flag is still its value (commander `<value>`)
        (w(&["--settings", "--resume"]), vec![flag(0..2, Some("--resume"), false)]),
    ] {
        assert_eq!(sm::settings_flags(&args), want, "{args:?}");
    }
    // reading settings does not change what the start flags say
    assert_eq!(sm::start_mode(&w(&["--settings", "a", "--resume", ID])), StartMode::ById(ID.into()));
}
