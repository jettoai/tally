//! What makes a Gemini screen sendable, over the same recordings as `gemini_tests`.

use crate::gemini_screen::compose::{judge, Compose};
use crate::gemini_screen::gate::{ready, Installed, OnDisk, Refusal};
use crate::gemini_tests::{listed, on, recorded, ticks, watch, world, Herd, PROMPT};
use std::cell::RefCell;
use tally_terminal_host::herdr_tui::Detection;


fn text_of(name: &str) -> String {
    recorded(name).text
}

#[test]
fn a_bare_cursor_row_offering_yes_or_allow_is_blocked() {
    // The manifest's own `^\s*❯.*(yes|allow)` shape: no box edge, only the row.
    let text = format!("  ❯ Yes, allow once\n{}", text_of("input-empty"));
    let d = Detection { text, ..on(recorded("input-empty"), 4000) };
    let o = watch(d, PROMPT);
    assert_eq!((o.state, o.rule_id.as_deref()), ("blocked", Some("apply_or_allow_change")));
}

#[test]
fn a_finished_box_quoting_a_dialog_reads_blocked_on_the_safe_side() {
    // Deliberate contract: a dialog's words inside any box are never read as `unknown`. Narrowing this
    // trades a safe wrong answer for a missed dialog on layouts that were never recorded.
    let quoting = text_of("shell-box-quote").replace("│ esc to cancel", "│ Allow execution of: rm -rf build");
    assert_ne!(quoting, text_of("shell-box-quote"), "the quote must have landed");
    let over_a_spinner = format!("│ Allow execution of: rm -rf build │\n{}", text_of("working"));
    for (name, text) in [("finished shell box", quoting), ("box above a spinner", over_a_spinner)] {
        let d = Detection { text, ..on(recorded("working"), 4000) };
        assert_eq!(watch(d, PROMPT).state, "blocked", "{name}");
    }
}

#[test]
fn the_age_of_a_screen_counts_from_before_the_request() {
    // Asked at 0, answered at 0.9 s, judged at 6.1 s: the answer is 5.2 s old but the screen it shows
    // was taken no later than the request, 6.1 s ago.
    let o = watch(on(recorded("working"), 4000), &[0, 900, 6100]);
    assert_eq!((o.state, o.detail_code), ("unknown", Some("stale")));
}

#[test]
fn only_an_empty_idle_input_box_is_sendable() {
    for (name, want) in [
        ("input-empty", Compose::Idle),
        ("quote-history", Compose::Idle),
        ("input-draft", Compose::Refused("draft")),
        // Spinner above the rule instead of the idle hint.
        ("working", Compose::Refused("no_hint")),
        // 0.35.3 removes the input box while a permission dialog is up; its option rows give it away.
        ("blocked", Compose::Refused("blocked")),
        ("shell-box-quote", Compose::Refused("shell_mode")),
    ] {
        assert_eq!(judge(&text_of(name)), want, "{name}");
    }
    // A box with the hint line missing, and a draft that wrapped onto a second row.
    let no_hint = text_of("input-empty").replace("? for shortcuts", "");
    assert_eq!(judge(&no_hint), Compose::Refused("no_hint"));
    let wrapped = text_of("input-draft").replace(" > half a draft sentence", " > half a draft sentence\n   that went on");
    assert_eq!(judge(&wrapped), Compose::Refused("draft"));
}

/// A live dialog's option rows above an empty, idle-looking input box: the manifest reads it
/// `unknown` (recorded dialog, its question reworded) so the box shape alone would say idle.
fn dialog_over_an_empty_box() -> String {
    let (blocked, empty) = (text_of("blocked").replace("Allow execution of: 'ls'?", "Do you want to proceed?"), text_of("input-empty"));
    let rule = |l: &&str| l.starts_with('─');
    let head: Vec<&str> = blocked.lines().take_while(|l| !rule(l)).collect();
    let tail: Vec<&str> = empty.lines().skip_while(|l| !l.contains("? for shortcuts")).collect();
    format!("{}\n{}\n", head.join("\n"), tail.join("\n"))
}

pub(crate) struct Ver(Result<&'static str, &'static str>, RefCell<Vec<(String, i64)>>);

pub(crate) fn ver(v: Result<&'static str, &'static str>) -> Ver {
    Ver(v, RefCell::default())
}

impl Installed for Ver {
    fn version(&self, script: &str, started_us: i64) -> Result<String, &'static str> {
        self.1.borrow_mut().push((script.into(), started_us));
        self.0.map(Into::into)
    }
}

/// The gate's answer and how many screen reads herdr was asked for.
fn gate(reply: Detection, installed: &dyn Installed) -> (Result<(), Refusal>, usize) {
    let p = world(&[4000]);
    let c = listed(&p);
    let herd = Herd::says(reply);
    let r = ready(&p, &herd, installed, &ticks(PROMPT).1, &c.agents[0]);
    (r, herd.asked.into_inner().len())
}

#[test]
fn each_recorded_screen_is_sendable_or_refused_for_its_own_reason() {
    for (name, want) in [
        ("input-empty", Ok(())),
        ("quote-history", Ok(())),
        ("input-draft", Err("draft")),
        ("working", Err("working")),
        ("blocked", Err("blocked")),
        ("shell-box-quote", Err("shell_mode")),
    ] {
        let (got, _) = gate(on(recorded(name), 4000), &ver(Ok("0.35.3")));
        assert_eq!(got, want.map_err(Refusal), "{name}");
    }
    // The foreground of `foreground-other` is not Gemini; on() above would hide that, so ask without it.
    assert_eq!(gate(recorded("foreground-other"), &ver(Ok("0.35.3"))).0, Err(Refusal("not_foreground")));
}

#[test]
fn a_dialog_the_manifest_misses_still_refuses_an_idle_looking_box() {
    let text = dialog_over_an_empty_box();
    assert_eq!(watch(Detection { text: text.clone(), ..on(recorded("input-empty"), 4000) }, PROMPT).state, "unknown", "the manifest does not see it");
    assert_eq!(judge(&text), Compose::Refused("blocked"));
    let bare = format!("  ❯ Yes, allow once\n{}", text_of("input-empty"));
    for text in [text, bare] {
        let (got, _) = gate(Detection { text, ..on(recorded("input-empty"), 4000) }, &ver(Ok("0.35.3")));
        assert_eq!(got, Err(Refusal("blocked")));
    }
}

#[test]
fn an_unreadable_or_unrecorded_version_refuses_before_herdr_is_asked() {
    for (v, code) in [(Err("version_unknown"), "version_unknown"), (Ok("0.73.0"), "version_unsupported"), (Ok(""), "version_unsupported")] {
        let installed = ver(v);
        let (got, asked) = gate(on(recorded("input-empty"), 4000), &installed);
        assert_eq!(got, Err(Refusal(code)));
        assert_eq!(asked, 0, "no screen read for {code}");
        // The install is read for the script the live process runs and the time it started.
        assert_eq!(*installed.1.borrow(), [("/opt/homebrew/bin/gemini".to_string(), 4000 * 1_000_000 + 1)]);
    }
}

#[test]
fn the_version_comes_from_the_install_the_process_started_from() {
    let dir = std::env::temp_dir().join(format!("gemini-version-{}", std::process::id()));
    let pkg = dir.join("lib/node_modules/@google/gemini-cli");
    std::fs::create_dir_all(pkg.join("dist")).unwrap();
    std::fs::create_dir_all(dir.join("bin")).unwrap();
    std::fs::write(pkg.join("dist/index.js"), "").unwrap();
    let write = |name: &str| std::fs::write(pkg.join("package.json"), format!(r#"{{"name":"{name}","version":"0.35.3"}}"#)).unwrap();
    std::os::unix::fs::symlink(pkg.join("dist/index.js"), dir.join("bin/gemini")).unwrap();
    let script = dir.join("bin/gemini").to_string_lossy().into_owned();
    let now_us = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_micros() as i64;
    write("@google/gemini-cli");
    // Installed before the process started: its version. Installed after: not what the process loaded.
    assert_eq!(OnDisk.version(&script, now_us + 60_000_000), Ok("0.35.3".to_string()));
    assert_eq!(OnDisk.version(&script, now_us - 60_000_000), Err("version_unknown"));
    write("some-other-package");
    assert_eq!(OnDisk.version(&script, now_us + 60_000_000), Err("version_unknown"));
    assert_eq!(OnDisk.version("/nonexistent/gemini", now_us), Err("version_unknown"));
    std::fs::remove_dir_all(&dir).unwrap();
}

fn refusals(reply: Detection, installed: &Ver, copies: &[u32]) -> Vec<Option<&'static str>> {
    let p = world(copies);
    let mut c = listed(&p);
    crate::gemini_screen::observe_with(&mut c, &p, &Herd::says(reply), installed, &ticks(PROMPT).1);
    c.agents.iter().map(|a| a.send_refusal).collect()
}

#[test]
fn only_a_gemini_the_same_read_shows_idle_with_an_empty_box_stops_saying_it_is_not_held() {
    let held = Some("not_tally_held");
    let ok = ver(Ok("0.35.3"));
    assert_eq!(refusals(on(recorded("input-empty"), 4000), &ok, &[4000]), [None]);
    assert_eq!(refusals(on(recorded("quote-history"), 4000), &ok, &[4000]), [None]);
    for name in ["input-draft", "working", "blocked", "shell-box-quote", "typed-line", "slash-menu"] {
        assert_eq!(refusals(on(recorded(name), 4000), &ok, &[4000]), [held], "{name}");
    }
    // A version with no recording, or none readable.
    assert_eq!(refusals(on(recorded("input-empty"), 4000), &ver(Ok("0.73.0")), &[4000]), [held]);
    assert_eq!(refusals(on(recorded("input-empty"), 4000), &ver(Err("version_unknown")), &[4000]), [held]);
    // Two windows that one name means: neither is sendable, however idle both look.
    let mut both = on(recorded("input-empty"), 4000);
    both.foreground_before = vec![4000, 4001];
    both.foreground_after = vec![4000, 4001];
    assert_eq!(refusals(both, &ok, &[4000, 4001]), [held, held]);
}

#[test]
fn a_quotation_in_the_history_is_not_a_permission_dialog() {
    // The same `❯ Yes, allow once` row: above the last message box it is history, below it it is a dialog.
    let quoted = format!("  ❯ Yes, allow once\n{}", text_of("quote-history"));
    let (got, _) = gate(Detection { text: quoted, ..on(recorded("quote-history"), 4000) }, &ver(Ok("0.35.3")));
    assert_eq!(got, Ok(()));
    let live = text_of("quote-history").replace("  Done.\n", "  Done.\n  ❯ Yes, allow once\n");
    assert!(live.contains("❯ Yes, allow once"));
    let (got, _) = gate(Detection { text: live, ..on(recorded("quote-history"), 4000) }, &ver(Ok("0.35.3")));
    assert_eq!(got, Err(Refusal("blocked")));
}

/// A package tree with two installs of Gemini (`a` 0.35.3 and `b` 0.73.0) and the links a process
/// could have started through, all made before `started_us` is read.
struct Links {
    dir: std::path::PathBuf,
}

impl Links {
    fn new(tag: &str) -> Links {
        let dir = std::env::temp_dir().join(format!("gemini-links-{tag}-{}", std::process::id()));
        for (name, version) in [("a", "0.35.3"), ("b", "0.73.0")] {
            let pkg = dir.join(format!("opt/{name}"));
            std::fs::create_dir_all(pkg.join("dist")).unwrap();
            std::fs::write(pkg.join("dist/index.js"), "").unwrap();
            std::fs::write(pkg.join("package.json"), format!(r#"{{"name":"@google/gemini-cli","version":"{version}"}}"#)).unwrap();
        }
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        Links { dir }
    }

    fn point(&self, link: &str, to: &str) {
        let link = self.dir.join(link);
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(self.dir.join(to), &link).unwrap();
    }

    fn script(&self, via: &str) -> String {
        self.dir.join(via).to_string_lossy().into_owned()
    }
}

impl Drop for Links {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn now_us() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_micros() as i64
}

#[test]
fn a_link_pointed_at_another_install_after_the_process_started_does_not_change_its_version() {
    // The executable is a link to the script (as `bin/gemini` is), pointing at b when the process starts.
    let l = Links::new("file");
    l.point("bin/gemini", "opt/b/dist/index.js");
    std::thread::sleep(std::time::Duration::from_millis(30));
    let started = now_us();
    assert_eq!(OnDisk.version(&l.script("bin/gemini"), started), Ok("0.73.0".to_string()), "what it started from");
    std::thread::sleep(std::time::Duration::from_millis(30));
    l.point("bin/gemini", "opt/a/dist/index.js");
    assert_eq!(OnDisk.version(&l.script("bin/gemini"), started), Err("version_unknown"), "the link now leads to 0.35.3, which the process never loaded");
}

#[test]
fn a_directory_link_pointed_at_another_install_after_the_process_started_does_not_change_its_version() {
    let l = Links::new("dir");
    l.point("gemini-cli", "opt/b");
    std::thread::sleep(std::time::Duration::from_millis(30));
    let started = now_us();
    assert_eq!(OnDisk.version(&l.script("gemini-cli/dist/index.js"), started), Ok("0.73.0".to_string()));
    std::thread::sleep(std::time::Duration::from_millis(30));
    l.point("gemini-cli", "opt/a");
    assert_eq!(OnDisk.version(&l.script("gemini-cli/dist/index.js"), started), Err("version_unknown"));
    // A chain of links that were all there before the start still resolves, `..` included, and a loop does not.
    l.point("gemini-cli", "opt/a");
    std::thread::sleep(std::time::Duration::from_millis(30));
    let later = now_us();
    std::os::unix::fs::symlink("../gemini-cli/dist/index.js", l.dir.join("bin/gem")).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(30));
    assert_eq!(OnDisk.version(&l.script("bin/gem"), now_us()), Ok("0.35.3".to_string()));
    assert_eq!(OnDisk.version(&l.script("bin/gem"), later), Err("version_unknown"), "the bin link itself is newer than this start");
    std::os::unix::fs::symlink(l.dir.join("loop2"), l.dir.join("loop1")).unwrap();
    std::os::unix::fs::symlink(l.dir.join("loop1"), l.dir.join("loop2")).unwrap();
    assert_eq!(OnDisk.version(&l.script("loop1/x"), now_us()), Err("version_unknown"));
}
