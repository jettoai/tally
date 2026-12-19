mod common;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use tally_session_send::listing::{render_hook, render_json, render_text, ListRow};
use tally_session_send::registry::{self, Record};
use tally_session_send::resolve::{resolve, Candidate, Op, Selector};

const WHY: &str = "This Codex session cannot accept direct input because it has no verified terminal target.";

/// Where the sidecars of every row below live (the resolver reads them; pids never repeat across tests).
fn state() -> &'static Path {
    static DIR: OnceLock<PathBuf> = OnceLock::new();
    DIR.get_or_init(|| common::scratch("listing"))
}

/// The sidecar a supervisor that serves pinned sends writes for `pid`'s window.
fn sidecar(sup: u32, address: &str, provider: &str, exact: bool) {
    let rec = Record {
        version: registry::VERSION,
        address: address.into(),
        supervisor_pid: sup,
        supervisor_start: "S".into(),
        provider: provider.into(),
        checkout: None,
        phase: "idle".into(),
        child_pid: None,
        child_start: None,
        conversation_id: None,
        binding_id: "B".into(),
        exact,
        interrupt: false,
    };
    // Tests share this directory and run in parallel: a reader must never see a half-written file.
    let tmp = state().join(format!("{sup}.{}.tmp", std::thread::current().name().unwrap_or("t").replace(':', "_")));
    std::fs::write(&tmp, serde_json::to_vec(&rec).unwrap()).unwrap();
    std::fs::rename(tmp, registry::path(state(), sup)).unwrap();
}

/// A window with an address has a sidecar that claims pinned sends; one without has none.
fn row(address: Option<&str>, pid: u32, dir: &str, provider: &str, state: &str, caps: &[&str]) -> ListRow {
    if let Some(a) = address {
        sidecar(pid + 1, a, provider, true);
    }
    ListRow {
        candidate: Candidate {
            address: address.map(Into::into),
            pid: Some(pid),
            supervisor_pid: Some(pid + 1),
            directory: Some(format!("/Users/a/workspace/{dir}")),
            provider: Some(provider.into()),
            state: Some(state.into()),
            supervisor_start: Some("S".into()),
            binding_id: address.map(|_| "B".into()),
        },
        send_capabilities: caps.iter().map(|s| s.to_string()).collect(),
        ..Default::default()
    }
}

const BOTH: &[&str] = &["type", "native_message"];
const TYPE: &[&str] = &["type"];

/// The 15-window machine of the list sample: crm/claude (td, supervisor 101) is the caller.
fn fifteen() -> Vec<ListRow> {
    let mut te = row(Some("te"), 110, "crm", "codex", "idle", &[]);
    te.refusal = Some(WHY.into());
    let mut big = row(None, 120, "bigdata", "codex", "idle", TYPE);
    big.candidate.supervisor_pid = Some(23395);
    vec![
        row(Some("tc"), 130, "tally", "claude", "working", BOTH),
        big,
        te,
        row(Some("tf"), 140, "tally", "claude", "idle", BOTH),
        row(Some("tg"), 150, "tally", "codex", "idle", TYPE),
        row(Some("th"), 160, ".claude", "claude", "idle", BOTH),
        row(Some("ti"), 170, "geo-slack-replier", "claude", "working", BOTH),
        row(Some("tj"), 180, "local-web", "codex", "idle", TYPE),
        row(Some("tk"), 190, "kooai", "claude", "sleeping", &[]),
        row(Some("tl"), 200, "kooai", "codex", "sleeping", &[]),
        row(Some("td"), 100, "crm", "claude", "idle", BOTH),
        row(Some("tm"), 210, "bigdata", "claude", "idle", BOTH),
        row(Some("tn"), 220, "specai", "claude", "idle", BOTH),
        row(Some("to"), 230, "voice", "claude", "working", BOTH),
        row(Some("tp"), 240, "alphaletter", "codex", "idle", TYPE),
    ]
}

fn tokens(line: &str) -> Vec<&str> {
    line.split_whitespace().collect()
}

#[test]
fn text_puts_self_first_then_its_directory_then_names() {
    let out = render_text(&fifteen(), Some(101), state(), None);
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines[0], format!("     NAME{}ADDR  STATE     SEND          REACH", " ".repeat(22)));
    assert_eq!(lines[1], format!("you  crm/claude{}td    idle      type,message  --target crm/claude", " ".repeat(16)));
    assert_eq!(tokens(lines[2]), ["crm/codex", "te", "idle", "-", "see", "note", "1"]);
    let names: Vec<&str> = lines[1..16].iter().map(|l| tokens(l)[if l.starts_with("you") { 1 } else { 0 }]).collect();
    assert_eq!(
        names,
        [
            "crm/claude",
            "crm/codex",
            ".claude/claude",
            "alphaletter/codex",
            "bigdata/claude",
            "bigdata/codex",
            "geo-slack-replier/claude",
            "kooai/claude",
            "kooai/codex",
            "local-web/codex",
            "specai/claude",
            "tally/claude#tc",
            "tally/claude#tf",
            "tally/codex",
            "voice/claude",
        ]
    );
    let big = lines.iter().find(|l| l.starts_with("     bigdata/codex")).unwrap();
    assert!(big.ends_with("type          restart it to make it addressable"), "{big}");
    assert!(!out.contains("--session"), "a window the resolver refuses is given no selector");
    let tc = lines.iter().find(|l| l.contains("tally/claude#tc")).unwrap();
    assert_eq!(tokens(tc), ["tally/claude#tc", "tc", "working", "type,message", "--target", "'tally/claude#tc'"]);
    let kooai = lines.iter().find(|l| l.contains("kooai/claude")).unwrap();
    assert!(kooai.contains("sleeping") && kooai.contains(" -  ") && kooai.ends_with("asleep: press Enter in it to resume"));
    assert_eq!(lines.len(), 17);
    assert_eq!(lines[16], format!("note 1  crm/codex: {WHY}"));
}

#[test]
fn self_outranks_a_same_directory_neighbour_that_sorts_before_it() {
    let out = render_text(&fifteen(), Some(141), state(), None);
    let lines: Vec<&str> = out.lines().collect();
    assert!(lines[1].starts_with("you  tally/claude#tf "), "{}", lines[1]);
    assert!(lines[2].starts_with("     tally/claude#tc "), "{}", lines[2]);
    assert!(lines[3].starts_with("     tally/codex "), "{}", lines[3]);
    assert!(lines[4].starts_with("     .claude/claude "), "{}", lines[4]);
}

#[test]
fn no_self_means_no_mark_and_name_order() {
    let out = render_text(&fifteen(), None, state(), None);
    assert!(!out.contains("you "));
    assert!(out.lines().nth(1).unwrap().starts_with("     .claude/claude "));
    assert_eq!(render_text(&fifteen(), Some(999_999), state(), None), out, "an unlisted self is no self");
}

#[test]
fn empty_roster_says_so() {
    assert_eq!(render_text(&[], Some(101), state(), None), "No window is supervised by Tally on this machine.\n");
}

#[test]
fn json_v1_has_every_field_and_no_external_key() {
    let v: Value = serde_json::from_str(&render_json(&fifteen(), Some(101), state(), None)).unwrap();
    let top: Vec<&str> = v.as_object().unwrap().keys().map(String::as_str).collect();
    assert_eq!(top.len(), 3);
    assert!(v.get("external").is_none());
    assert_eq!(v["version"], 1);
    assert_eq!(v["self"], "crm/claude");
    let w = v["windows"].as_array().unwrap();
    assert_eq!(w.len(), 15);
    let mut keys: Vec<&str> = w[0].as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort();
    assert_eq!(
        keys,
        [
            "address",
            "backgroundTasks",
            "backgroundTasksTotal",
            "base",
            "consumedTurn",
            "directory",
            "doneUnseen",
            "isSelf",
            "label",
            "lastTurn",
            "parent",
            "pid",
            "provider",
            "reach",
            "refusal",
            "seenTurn",
            "sendVia",
            "state",
            "stateSource",
            "supervisorPid",
            "turnsCompleted",
            "worktree"
        ]
    );
    assert_eq!(w[0]["label"], "crm/claude");
    assert_eq!(w[0]["supervisorPid"], 101);
    assert_eq!(w[0]["sendVia"], serde_json::json!(["type", "native_message"]));
    assert_eq!(w[0]["reach"], "--target crm/claude");
    assert_eq!(w[0]["isSelf"], true);
    assert_eq!(w[1]["label"], "crm/codex");
    assert_eq!(w[1]["refusal"], WHY);
    assert!(w[1]["reach"].is_null());
    let tc = w.iter().find(|x| x["address"] == "tc").unwrap();
    assert_eq!((tc["label"].as_str(), tc["base"].as_str()), (Some("tally/claude#tc"), Some("tally/claude")));
    let big = w.iter().find(|x| x["label"] == "bigdata/codex").unwrap();
    assert!(big["address"].is_null());
    assert!(big["reach"].is_null(), "no sidecar, so no selector");
    assert_eq!(w.iter().filter(|x| x["isSelf"] == true).count(), 1);
}

#[test]
fn json_without_self_has_null_self() {
    let v: Value = serde_json::from_str(&render_json(&fifteen(), None, state(), None)).unwrap();
    assert!(v["self"].is_null());
}

#[test]
fn hook_names_self_and_lists_how_to_reach_the_others() {
    let out = render_hook(&fifteen(), Some(101), state());
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines[0], "Tally windows on this machine (you are crm/claude, address td). Names are <checkout>/<provider>;");
    assert_eq!(
        lines[1],
        "send with `tally message <provider> --target <name>` (a native message, any length) or `tally type <provider> --target <name>` (one line of at most 200 bytes, then Return)."
    );
    assert_eq!(lines[2], "- crm/codex (te) idle: cannot be sent to now; `tally session list` says why");
    assert!(lines.contains(&"- tally/claude#tc (tc) working: tally message claude --target 'tally/claude#tc'"));
    // a Codex window that can only be typed into is told the one-line limit, which is what a long text trips over
    assert!(lines.contains(&"- tally/codex (tg) idle: tally type codex --target tally/codex (one line, 200 bytes at most; for long text write a file and send its path)"));
    assert!(lines.contains(&"- bigdata/codex (no address) idle: cannot be sent to until it is restarted"));
    assert!(!lines.iter().any(|l| l.starts_with("- crm/claude ")), "self is the header, not a row");
    assert_eq!(lines.len(), 2 + 14);
}

#[test]
fn hook_sends_a_codex_window_that_has_a_native_route_a_message_not_typing() {
    // pids no other test in this file uses: the sidecar dir is shared, keyed by supervisor pid
    let rows = vec![row(Some("tg"), 950, "tally", "codex", "idle", BOTH), row(Some("th"), 960, "web", "codex", "idle", TYPE)];
    let out = render_hook(&rows, None, state());
    assert!(out.lines().any(|l| l == "- tally/codex (tg) idle: tally message codex --target tally/codex"), "{out}");
    assert!(out.lines().any(|l| l.starts_with("- web/codex (th) idle: tally type codex --target web/codex (one line")), "{out}");
}

#[test]
fn hook_caps_at_twenty_and_counts_the_rest() {
    let many: Vec<ListRow> =
        (0..25).map(|i| row(Some(&format!("t{i:02}")), 1000 + i * 10, &format!("r{i:02}"), "claude", "idle", BOTH)).collect();
    let out = render_hook(&many, None, state());
    let lines: Vec<&str> = out.lines().collect();
    assert!(lines[0].starts_with("This window is not supervised by Tally and cannot be addressed. Names are"));
    assert_eq!(lines.iter().filter(|l| l.starts_with("- ")).count(), 20);
    assert_eq!(*lines.last().unwrap(), "(and 5 more: tally session list)");
    let exact: Vec<ListRow> = many.into_iter().take(20).collect();
    assert!(!render_hook(&exact, None, state()).contains("more:"));
}

/// The list gives a selector exactly when the send path's resolver takes it to that row (Op::Send).
#[test]
fn a_selector_is_given_exactly_when_the_resolver_takes_it() {
    let mut rows = fifteen();
    // Addressed but its supervisor does not claim pinned sends; and a window with a binding but no address.
    let loose = row(Some("tz"), 300, "loose", "codex", "idle", TYPE);
    sidecar(301, "tz", "codex", false);
    let mut bare = row(None, 310, "bare", "claude", "idle", BOTH);
    sidecar(311, "ty", "claude", true);
    bare.candidate.binding_id = Some("B".into());
    rows.extend([loose, bare]);
    let v: Value = serde_json::from_str(&render_json(&rows, None, state(), None)).unwrap();
    let cands: Vec<Candidate> = rows.iter().map(|r| r.candidate.clone()).collect();
    let mut given = 0;
    for w in v["windows"].as_array().unwrap() {
        let sup = w["supervisorPid"].as_u64().unwrap() as u32;
        let i = rows.iter().position(|r| r.candidate.supervisor_pid == Some(sup)).unwrap();
        let provider = rows[i].candidate.provider.as_deref();
        let sendable = !rows[i].send_capabilities.is_empty();
        let accepted = match w["reach"].as_str() {
            Some(sel) => {
                given += 1;
                let selector = match sel.strip_prefix("--session ") {
                    Some(p) => Selector::Session(p.parse().unwrap()),
                    None => Selector::Label(sel.strip_prefix("--target ").unwrap().trim_matches('\'')),
                };
                resolve(&cands, selector, provider, Op::Send, state()).is_ok_and(|r| r.row() == i)
            }
            None => {
                let by_pid = resolve(&cands, Selector::Session(sup), provider, Op::Send, state());
                !sendable || by_pid.is_err()
            }
        };
        assert!(accepted, "{}: reach {:?} disagrees with the resolver", w["label"], w["reach"]);
    }
    assert_eq!(given, 12, "11 addressed windows with a claim, plus the bare one the resolver takes by pid");
    let find = |l: &str| v["windows"].as_array().unwrap().iter().find(|w| w["label"] == l).unwrap().clone();
    assert_eq!(find("bare/claude")["reach"], "--session 311");
    assert!(find("loose/codex")["reach"].is_null());
}

#[test]
fn a_name_a_shell_would_split_is_quoted_in_every_rendering() {
    let rows = vec![
        row(Some("t7"), 400, "t7 notes", "claude", "idle", BOTH),
        row(Some("t8"), 410, "it's", "claude", "idle", BOTH),
        row(Some("t9"), 420, "plain", "claude", "idle", BOTH),
    ];
    let v: Value = serde_json::from_str(&render_json(&rows, None, state(), None)).unwrap();
    let reach = |l: &str| v["windows"].as_array().unwrap().iter().find(|w| w["label"] == l).unwrap()["reach"].clone();
    assert_eq!(reach("t7 notes/claude"), "--target 't7 notes/claude'");
    assert_eq!(reach("it's/claude"), r"--target 'it'\''s/claude'");
    assert_eq!(reach("plain/claude"), "--target plain/claude");
    let hook = render_hook(&rows, None, state());
    assert!(hook.contains("tally message claude --target 't7 notes/claude'"), "{hook}");
    assert!(render_text(&rows, None, state(), None).contains("--target 't7 notes/claude'"));
}

/// A name holding `#` is quoted: bash reads a word starting with it as a comment, zsh -o extendedglob
/// reads it as a glob anywhere. The selector pasted into either shell must hand back the name itself.
#[test]
fn a_name_holding_a_hash_survives_bash_and_zsh() {
    let rows = vec![
        row(Some("t1"), 600, "#notes", "claude", "idle", BOTH),
        row(Some("t2"), 610, "twin", "claude", "idle", BOTH),
        row(Some("t3"), 620, "twin", "claude", "idle", BOTH),
    ];
    let v: Value = serde_json::from_str(&render_json(&rows, None, state(), None)).unwrap();
    let windows = v["windows"].as_array().unwrap();
    assert_eq!(windows.len(), 3);
    for w in windows {
        let label = w["label"].as_str().unwrap();
        let word = w["reach"].as_str().unwrap_or_else(|| panic!("{label}: no reach in {w}")).strip_prefix("--target ").unwrap();
        assert!(word.starts_with('\''), "{label}: {word} is not quoted");
        for (shell, flags) in [("/bin/bash", &[][..]), ("/bin/zsh", &["-o", "extendedglob"][..])] {
            assert!(Path::new(shell).exists(), "{shell} missing: the test would pass without checking it");
            let out = std::process::Command::new(shell).args(flags)
                .args(["-c", &format!("printf '%s\\n' {word}")]).output().unwrap();
            assert_eq!(String::from_utf8_lossy(&out.stdout), format!("{label}\n"), "{shell}: {word}");
        }
    }
}

/// An addressed dry run names the window it chose in the words `tally session list --json` gives it
/// (`windows[].label`, `.address`, `.isSelf`), for every row: a short address resolves to the canonical
/// label, twins carry `#<address>`, an outside window is not "you", a nested agent (whose process tree gave
/// no supervisor) is not "you", and the caller's own window is.
#[test]
fn a_dry_run_names_its_window_as_the_list_does() {
    use tally_session_send::listing::window_view;
    let rows = vec![
        row(Some("tc"), 7100, "dry", "claude", "idle", &["type"]),
        row(Some("tf"), 7200, "dry", "claude", "idle", &["type"]),
        row(Some("te"), 7300, "solo", "codex", "idle", &["type"]),
    ];
    let cands: Vec<Candidate> = rows.iter().map(|r| r.candidate.clone()).collect();
    let me = rows[0].candidate.supervisor_pid;
    for self_supervisor in [None, me, rows[2].candidate.supervisor_pid] {
        let listed: Value = serde_json::from_str(&render_json(&rows, self_supervisor, state(), None)).unwrap();
        for (i, c) in cands.iter().enumerate() {
            let want = listed["windows"].as_array().unwrap().iter().find(|w| w["supervisorPid"] == c.supervisor_pid.unwrap()).unwrap();
            let got = window_view(&cands, i, self_supervisor).unwrap();
            assert_eq!(want["label"], got.label.as_str(), "row {i}");
            assert_eq!(want["address"], got.address.as_deref().map_or(Value::Null, Into::into), "row {i}");
            assert_eq!(want["isSelf"], got.is_self, "row {i}");
        }
    }
    // The short address `tf` resolves to the canonical, suffixed label; the unshared one is bare.
    assert_eq!(window_view(&cands, 1, None).unwrap().label, "dry/claude#tf");
    assert_eq!(window_view(&cands, 2, None).unwrap().label, "solo/codex");
    // A window outside the caller's, and a nested agent whose tree resolved no supervisor, are not "you".
    assert!(!window_view(&cands, 1, me).unwrap().is_self && !window_view(&cands, 0, None).unwrap().is_self);
    assert!(window_view(&cands, 0, me).unwrap().is_self);
    assert!(window_view(&cands, 9, me).is_none());
}
