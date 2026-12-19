//! Design 10.2: how a real Claude Code merges hook settings, one fresh sandbox per cell.
//!
//! Each cell plants Rust sentinels (`tally-ptycheck sentinel`) in the layers it names, starts the real
//! binary once with nothing typed, and counts how often each sentinel ran. The expected counts come from
//! the official settings text (hooks merge across layers, `disableAllHooks` ranks by layer) where it says,
//! and otherwise are what Claude Code 2.1.348 was OBSERVED to do (second `--settings` replaces the first,
//! hooks wait for folder trust, the status line runs twice at start); a cell that
//! differs prints DIFF with the actual counts and is a finding, not a failure of the tool. The run fails
//! only if the control cell (the user layer alone) does not see its sentinel exactly once, because then
//! no other cell means anything.

use crate::claude_sandbox::{plain, shell_quote, Opts, Sandbox};
use serde_json::{json, Value};

type Expect = Vec<(&'static str, usize)>;
type Plan = fn(&Sandbox) -> (Opts, Expect);

fn hooks(s: &Sandbox, tag: &str) -> Value {
    json!({"hooks": {"SessionStart": [{"hooks": [s.hook(tag)]}]}})
}

fn with_args(args: Vec<String>) -> Opts {
    Opts { args, ..Opts::default() }
}

fn js(v: &Value) -> String {
    serde_json::to_string(v).unwrap()
}

fn user(s: &Sandbox, tag: &str) {
    s.write_json(&s.config.join("settings.json"), &hooks(s, tag));
}

fn control(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (Opts::default(), vec![("U", 1)])
}

fn four_layers(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    s.write_json(&s.cwd.join(".claude/settings.json"), &hooks(s, "P"));
    s.write_json(&s.cwd.join(".claude/settings.local.json"), &hooks(s, "L"));
    (with_args(vec!["--settings".into(), js(&hooks(s, "C"))]), vec![("U", 1), ("P", 1), ("L", 1), ("C", 1)])
}

fn same_matcher(s: &Sandbox) -> (Opts, Expect) {
    s.write_json(&s.config.join("settings.json"), &json!({"hooks": {"SessionStart": [{"matcher": "startup", "hooks": [s.hook("U")]}]}}));
    let cli = json!({"hooks": {"SessionStart": [{"matcher": "startup", "hooks": [s.hook("C")]}]}});
    (with_args(vec!["--settings".into(), js(&cli)]), vec![("U", 1), ("C", 1)])
}

fn inline_with_existing(s: &Sandbox) -> (Opts, Expect) {
    s.write_json(&s.config.join("settings.json"), &json!({"hooks": {"SessionStart": [{"hooks": [s.hook("U")]}], "Notification": [{"hooks": [s.hook("N")]}]}, "env": {"PTYCHECK_KEPT": "1"}}));
    (with_args(vec!["--settings".into(), js(&hooks(s, "C"))]), vec![("U", 1), ("C", 1), ("N", 0)])
}

fn settings_path(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    let file = s.cwd.join("my settings.json");
    s.write_json(&file, &hooks(s, "F"));
    (with_args(vec!["--settings".into(), file.display().to_string()]), vec![("U", 1), ("F", 1)])
}

fn settings_path_equals(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    let file = s.cwd.join("eq.json");
    s.write_json(&file, &hooks(s, "F"));
    (with_args(vec![format!("--settings={}", file.display())]), vec![("U", 1), ("F", 1)])
}

fn settings_equals_json(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (with_args(vec![format!("--settings={}", js(&hooks(s, "C")))]), vec![("U", 1), ("C", 1)])
}

fn dup_ab(s: &Sandbox) -> (Opts, Expect) {
    (with_args(vec!["--settings".into(), js(&hooks(s, "A")), "--settings".into(), js(&hooks(s, "B"))]), vec![("A", 0), ("B", 1)])
}

fn dup_ba(s: &Sandbox) -> (Opts, Expect) {
    (with_args(vec!["--settings".into(), js(&hooks(s, "B")), "--settings".into(), js(&hooks(s, "A"))]), vec![("A", 1), ("B", 0)])
}

fn dup_keys_json(s: &Sandbox) -> (Opts, Expect) {
    // Two "hooks" keys in one object, written by hand so both survive.
    let (a, b) = (js(&hooks(s, "A")["hooks"]), js(&hooks(s, "B")["hooks"]));
    (with_args(vec!["--settings".into(), format!("{{\"hooks\":{a},\"hooks\":{b}}}")]), vec![("A", 0), ("B", 1)])
}

fn statusline(s: &Sandbox) -> (Opts, Expect) {
    let exe = std::env::current_exe().unwrap().display().to_string();
    let cmd = format!("exec {} sentinel {} SL STATUSMARK", shell_quote(&exe), shell_quote(&s.log.display().to_string()));
    s.write_json(&s.config.join("settings.json"), &json!({"statusLine": {"type": "command", "command": cmd}}));
    // The one-time "try the new fullscreen renderer?" dialog stops the status line from drawing and
    // nothing may be typed to answer it, so the renderer is opted out of for this cell.
    let opts = Opts { args: vec!["--settings".into(), js(&hooks(s, "C"))], extra_env: vec![("CLAUDE_CODE_NO_FLICKER".into(), "0".into())], ..Opts::default() };
    (opts, vec![("C", 1), ("SL", 2)])
}

fn user_true_project_false(s: &Sandbox) -> (Opts, Expect) {
    let mut u = hooks(s, "U");
    u["disableAllHooks"] = json!(true);
    s.write_json(&s.config.join("settings.json"), &u);
    let mut p = hooks(s, "P");
    p["disableAllHooks"] = json!(false);
    s.write_json(&s.cwd.join(".claude/settings.json"), &p);
    (Opts::default(), vec![("U", 1), ("P", 1)])
}

fn cli_disable(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (with_args(vec!["--settings".into(), js(&json!({"disableAllHooks": true}))]), vec![("U", 0)])
}

fn cli_disable_then_inject(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (with_args(vec!["--settings".into(), js(&json!({"disableAllHooks": true})), "--settings".into(), js(&hooks(s, "C"))]), vec![("U", 1), ("C", 1)])
}

fn untrusted(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    s.write_json(&s.cwd.join(".claude/settings.json"), &hooks(s, "P"));
    (Opts { trusted: false, args: vec!["--settings".into(), js(&hooks(s, "C"))], ..Opts::default() }, vec![("U", 0), ("P", 0), ("C", 0)])
}

fn not_signed_in(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (Opts { fake_key: false, ..Opts::default() }, vec![("U", 1)])
}

/// The arguments the real `settings::inject` returns for `args`, with a sentinel standing in as our handler.
fn injected(s: &Sandbox, args: &[String]) -> Opts {
    use tally_terminal_host::claude_start::settings::{inject, Injection};
    let command = s.hook("T")["command"].as_str().unwrap().to_string();
    match inject(args, &command) {
        Injection::Injected(a) => with_args(a),
        Injection::Skipped(why) => panic!("inject skipped: {why:?}"),
    }
}

fn injected_none(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    (injected(s, &["--model".into(), "sonnet".into()]), vec![("U", 1), ("T", 1)])
}

fn injected_into_user_inline(s: &Sandbox) -> (Opts, Expect) {
    user(s, "U");
    let theirs = json!({"hooks": {"SessionStart": [{"hooks": [s.hook("V")]}], "Stop": [{"hooks": [s.hook("N")]}]}, "env": {"BIG": 12345678901234567890u64}});
    (injected(s, &["--settings".into(), serde_json::to_string_pretty(&theirs).unwrap()]), vec![("U", 1), ("V", 1), ("T", 1), ("N", 0)])
}

const CELLS: &[(&str, Plan)] = &[
    ("control-user-only", control),
    ("injected-no-user-settings", injected_none),
    ("injected-into-user-inline", injected_into_user_inline),
    ("four-layers", four_layers),
    ("same-matcher", same_matcher),
    ("inline-with-existing", inline_with_existing),
    ("settings-path-with-space", settings_path),
    ("settings-path-equals", settings_path_equals),
    ("settings-equals-json", settings_equals_json),
    ("duplicate-settings-AB", dup_ab),
    ("duplicate-settings-BA", dup_ba),
    ("duplicate-keys-in-json", dup_keys_json),
    ("existing-statusline", statusline),
    ("user-true-project-false", user_true_project_false),
    ("cli-disable", cli_disable),
    ("cli-disable-then-inject", cli_disable_then_inject),
    ("untrusted-folder", untrusted),
    ("not-signed-in", not_signed_in),
];

fn wire(v: &[(String, usize)]) -> String {
    v.iter().map(|(t, n)| format!("{t}={n}")).collect::<Vec<_>>().join(" ")
}

/// `tally-ptycheck claude-settings-matrix <claude executable> [cell|all]`.
pub fn cli(claude: &str, which: &str) -> i32 {
    let (mut matched, mut diff, mut run) = (0, 0, 0);
    let mut control_ok = false;
    for (name, plan) in CELLS.iter().filter(|(n, _)| which == "all" || *n == which) {
        let s = match Sandbox::new(name, claude) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("{e}");
                return 2;
            }
        };
        let (opts, expect) = plan(&s);
        let mut kid = [s.start(&opts)];
        let waits_for_all = expect.iter().all(|(_, n)| *n > 0);
        s.watch(&mut kid, if waits_for_all { 25 } else { 14 }, 4, || waits_for_all && expect.iter().all(|(t, n)| s.sentinel_lines(t).len() >= *n));
        let screen = plain(&kid[0].output);
        let got: Vec<(String, usize)> = expect.iter().map(|(t, _)| (t.to_string(), s.sentinel_lines(t).len())).collect();
        let want: Vec<(String, usize)> = expect.iter().map(|(t, n)| (t.to_string(), *n)).collect();
        let same = want == got;
        println!("{} {name}: expected [{}] got [{}]", if same { "MATCH" } else { "DIFF " }, wire(&want), wire(&got));
        let flags = ["Do you trust", "trust this folder", "Select login method", "Choose the text style", "API key", "disableAllHooks", "STATUSMARK", "Welcome"];
        let seen: Vec<&str> = flags.iter().copied().filter(|f| screen.contains(f)).collect();
        println!("      screen markers: {seen:?}; log: {:?}", std::fs::read_to_string(&s.log).unwrap_or_default().lines().collect::<Vec<_>>());
        if std::env::var("PTYCHECK_SHOW_SCREEN").is_ok() {
            let lines: Vec<&str> = screen.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
            println!("      screen tail: {:?}", &lines[lines.len().saturating_sub(14)..]);
        }
        if *name == "control-user-only" {
            control_ok = same;
        }
        s.end(kid.into_iter().next().unwrap());
        run += 1;
        if same { matched += 1 } else { diff += 1 }
        if *name == "control-user-only" && !control_ok {
            println!("control cell failed: the sandbox does not reach SessionStart, no other cell is meaningful");
            return 1;
        }
    }
    println!("claude-settings-matrix: {run} cells, {matched} match, {diff} differ; managed-only policy: not run (no isolated managed environment)");
    i32::from(run == 0)
}
