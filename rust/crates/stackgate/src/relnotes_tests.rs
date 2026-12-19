//! Tests of the release notes helpers. Expected values are written out by hand (tags, documents, appcast
//! text), never computed with the code under test. Repos are real temporary git repos; appcast checks run
//! the real xmllint.
use crate::relnotes::*;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn g(root: &str, args: &[&str]) -> String {
    let out = Command::new("git").args(["-C", root, "-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false"]).args(args).output().unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn scratch(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("relnotes-test-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    d
}

fn repo(name: &str) -> (String, PathBuf) {
    let d = scratch(name);
    let root = d.to_str().unwrap().to_string();
    g(&root, &["init", "-q", "-b", "main"]);
    (root, d)
}

fn commit_file(root: &str, rel: &str, body: &str) -> String {
    let p = PathBuf::from(root).join(rel);
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(p, body).unwrap();
    g(root, &["add", "-A"]);
    g(root, &["commit", "-q", "-m", rel]);
    g(root, &["rev-parse", "HEAD"])
}

#[test]
fn tags_compare_by_number_not_by_text() {
    assert_eq!(tag_key("v0.85.149-1850"), vec![0, 85, 149, 1850]);
    assert_eq!(highest_tag(&["v0.85.93", "v0.85.100", "v0.9.0"]), Some("v0.85.100"));
    assert_eq!(highest_tag(&["v0.85.149-1850", "v0.85.149-1851", "v0.85.148-1999"]), Some("v0.85.149-1851"));
    assert_eq!(highest_tag(&["v0.0.9", "v0.0.10"]), Some("v0.0.10"));
    assert_eq!(highest_tag(&["release-9.9.9", "vfoo", "v0.1.0"]), Some("v0.1.0"));
    assert_eq!(highest_tag(&["release-9.9.9", "vfoo"]), None);
    assert_eq!(highest_tag(&[]), None);
}

#[test]
fn base_is_the_highest_tag_and_its_ledger_is_the_previous_one() {
    let (root, d) = repo("base");
    let a = commit_file(&root, "a.txt", "a");
    g(&root, &["tag", "v0.0.9"]);
    let b = commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.10"}]}"#);
    g(&root, &["tag", "v0.0.10"]);
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.11"}]}"#); // HEAD, untagged: not the base's ledger
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.10 {b}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), r#"{"releases":[{"version":"0.0.10"}]}"#);
    assert_ne!(a, b);
}

#[test]
fn base_ignores_a_higher_tag_off_head_history() {
    let (root, d) = repo("base-side-tag");
    let main_base = commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.10"}]}"#);
    g(&root, &["tag", "v0.0.10"]);
    g(&root, &["checkout", "-q", "-b", "hotfix"]);
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.12"}]}"#);
    g(&root, &["tag", "v0.0.12"]); // higher number, but never merged back: not an ancestor of HEAD
    g(&root, &["checkout", "-q", "main"]);
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.11"}]}"#); // HEAD, untagged
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.10 {main_base}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), r#"{"releases":[{"version":"0.0.10"}]}"#);
}

#[test]
fn base_takes_a_release_source_ref_over_a_lower_tag_and_a_lower_unmerged_source_is_ignored() {
    let (root, d) = repo("base-source");
    let a = commit_file(&root, "a.txt", "a");
    g(&root, &["tag", "v0.0.9"]);
    g(&root, &["checkout", "-q", "-b", "old"]);
    let old = commit_file(&root, "old.txt", "o"); // a lower release whose source never came back: not newer than the base
    g(&root, &["checkout", "-q", "main"]);
    g(&root, &["update-ref", "refs/tally/source/v0.0.5", &old]);
    let b = commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.10"}]}"#);
    g(&root, &["update-ref", "refs/tally/source/v0.0.10", &b]); // the public tag v0.0.10 is not in this history, its source is
    commit_file(&root, "c.txt", "c");
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.10 {b}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), r#"{"releases":[{"version":"0.0.10"}]}"#);
    assert_ne!(a, b);
}

#[test]
fn base_refuses_when_a_newer_release_source_is_not_merged_into_head() {
    let (root, d) = repo("base-missed-merge");
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.9"}]}"#); // a base with a ledger: not a first v2 release
    g(&root, &["tag", "v0.0.9"]);
    g(&root, &["checkout", "-q", "-b", "prepare"]);
    let prepared = commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.10"}]}"#);
    g(&root, &["checkout", "-q", "main"]);
    g(&root, &["update-ref", "refs/tally/source/v0.0.10", &prepared]); // released from `prepare`, never merged back
    commit_file(&root, "c.txt", "c");
    let out = d.join("prior.json");
    let e = base(&root, out.to_str().unwrap()).unwrap_err();
    assert!(e.contains("v0.0.10") && e.contains("not merged into HEAD"), "{e}");
    assert!(!out.exists(), "nothing is written for a base that was refused");
    // and with the source ref gone the old base is still readable: only the newer unmerged release blocks
    g(&root, &["update-ref", "-d", "refs/tally/source/v0.0.10"]);
    assert!(base(&root, out.to_str().unwrap()).unwrap().starts_with("v0.0.9 "));
}

const EMPTY_PRIOR: &str = "{\"schemaVersion\":2,\"releases\":[],\"held\":[]}\n";
const CFG: &str = "release-notes/config.json";

fn drop_file(root: &str, rel: &str) {
    g(root, &["rm", "-q", rel]);
    g(root, &["commit", "-q", "-m", &format!("rm {rel}")]);
}

#[test]
fn a_first_v2_release_starts_after_the_commit_that_added_the_config() {
    let (root, d) = repo("first");
    commit_file(&root, "a.txt", "a");
    g(&root, &["tag", "v0.0.1"]);
    let b = commit_file(&root, "b.txt", "b"); // legacy work after the base, before v2
    commit_file(&root, CFG, "{}"); // the v2 cutover
    commit_file(&root, "d.txt", "d");
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.1 {b}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), EMPTY_PRIOR);
}

#[test]
fn the_cutover_applies_when_the_base_is_a_hotfix_beside_it() {
    let (root, d) = repo("first-hotfix");
    commit_file(&root, "a.txt", "a");
    g(&root, &["checkout", "-q", "-b", "hotfix"]);
    commit_file(&root, "hot.txt", "h");
    g(&root, &["tag", "v0.0.1"]); // released from the side branch, merged back after the cutover
    g(&root, &["checkout", "-q", "main"]);
    let b = commit_file(&root, "b.txt", "b");
    commit_file(&root, CFG, "{}");
    g(&root, &["merge", "-q", "--no-ff", "-m", "merge hotfix", "hotfix"]);
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.1 {b}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), EMPTY_PRIOR);
}

#[test]
fn no_config_ever_added_is_an_error() {
    let (root, d) = repo("first-no-config");
    commit_file(&root, "a.txt", "a");
    g(&root, &["tag", "v0.0.1"]);
    commit_file(&root, "b.txt", "b");
    let out = d.join("prior.json");
    let e = base(&root, out.to_str().unwrap()).unwrap_err();
    assert!(e.contains("no v2 cutover"), "{e}");
    assert!(!out.exists());
}

#[test]
fn a_config_added_twice_is_ambiguous() {
    let (root, d) = repo("first-twice");
    commit_file(&root, "a.txt", "a");
    g(&root, &["tag", "v0.0.1"]);
    commit_file(&root, CFG, "{}");
    drop_file(&root, CFG);
    commit_file(&root, CFG, "{}"); // deleted and added again: the cutover cannot be moved forward this way
    let out = d.join("prior.json");
    let e = base(&root, out.to_str().unwrap()).unwrap_err();
    assert!(e.contains("ambiguous"), "{e}");
    assert!(!out.exists());
}

#[test]
fn a_base_after_the_cutover_without_a_ledger_is_an_error() {
    let (root, d) = repo("first-chain-broken");
    commit_file(&root, "a.txt", "a");
    commit_file(&root, CFG, "{}");
    commit_file(&root, "b.txt", "b");
    g(&root, &["tag", "v0.0.1"]); // released after v2 wiring, yet the tree has no ledger
    commit_file(&root, "c.txt", "c");
    let out = d.join("prior.json");
    let e = base(&root, out.to_str().unwrap()).unwrap_err();
    assert!(e.contains("ledger chain is broken"), "{e}");
    assert!(!out.exists());
}

#[test]
fn a_base_with_a_ledger_never_uses_the_cutover() {
    let (root, d) = repo("ledger-base");
    commit_file(&root, "a.txt", "a");
    commit_file(&root, CFG, "{}");
    let l = commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.2"}]}"#);
    g(&root, &["tag", "v0.0.2"]);
    drop_file(&root, CFG);
    commit_file(&root, CFG, "{}"); // history that would make the cutover ambiguous, after the first v2 release
    let out = d.join("prior.json");
    assert_eq!(base(&root, out.to_str().unwrap()).unwrap(), format!("v0.0.2 {l}"));
    assert_eq!(fs::read_to_string(&out).unwrap(), r#"{"releases":[{"version":"0.0.2"}]}"#);
}

#[test]
fn no_tag_is_an_error_not_a_guess() {
    let (root, d) = repo("notags");
    commit_file(&root, "a.txt", "a");
    let out = d.join("prior.json");
    let e = base(&root, out.to_str().unwrap()).unwrap_err();
    assert!(e.contains("no published tag"), "{e}");
    assert!(!out.exists());
}

#[test]
fn the_target_must_be_a_full_sha_equal_to_head_with_a_clean_release_notes_dir() {
    let (root, d) = repo("target");
    let first = commit_file(&root, "release-notes/releases.json", "{}");
    let head = commit_file(&root, "b.txt", "b");
    assert!(target(&root, &head).is_ok());
    assert!(target(&root, &head[..39]).unwrap_err().contains("40 hex"));
    assert!(target(&root, &head.to_uppercase()).unwrap_err().contains("40 hex"));
    assert!(target(&root, &first).unwrap_err().contains("not the checked-out HEAD"));
    fs::write(d.join("release-notes/untracked.json"), "{}").unwrap();
    assert!(target(&root, &head).unwrap_err().contains("uncommitted"));
    fs::remove_file(d.join("release-notes/untracked.json")).unwrap();
    assert!(target(&root, &head).is_ok());
    fs::write(d.join(".gitignore"), "ignored.json\n").unwrap();
    g(&root, &["add", "-A"]);
    g(&root, &["commit", "-q", "-m", "ignore"]);
    let head = g(&root, &["rev-parse", "HEAD"]);
    fs::write(d.join("release-notes/ignored.json"), "{}").unwrap();
    assert!(target(&root, &head).unwrap_err().contains("uncommitted"));
}

#[test]
fn the_ledger_version_is_the_newest_release_and_must_match_when_asked() {
    assert_eq!(latest_version(r#"{"releases":[{"version":"0.0.3"},{"version":"0.0.2"}]}"#).unwrap(), "0.0.3");
    assert!(latest_version(r#"{"releases":[]}"#).unwrap_err().contains("no release"));
    assert!(latest_version("not json").unwrap_err().contains("not JSON"));
    let (root, _d) = repo("ledger");
    commit_file(&root, "a.txt", "a");
    assert!(ledger(&root, "HEAD", None).unwrap_err().contains("no release-notes/releases.json"));
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.3"}]}"#);
    assert_eq!(ledger(&root, "HEAD", None).unwrap(), "0.0.3");
    assert_eq!(ledger(&root, "HEAD", Some("0.0.3")).unwrap(), "0.0.3");
    assert!(ledger(&root, "HEAD", Some("0.0.4")).unwrap_err().contains("ends at 0.0.3, not 0.0.4"));
}

const SHARED: &str = "<!doctype html>\n<html lang=\"en\">\n<head>\n<title>Version 0.0.3</title>\n</head>\n<body>\n<h1>Version 0.0.3</h1>\n<h2>Improved</h2>\n<ul>\n<li>Faster wake.</li>\n</ul>\n</body>\n</html>\n";
const PRO: &str = "<!doctype html>\n<html lang=\"en\">\n<head>\n<title>Version 0.0.3</title>\n</head>\n<body>\n<h1>Version 0.0.3</h1>\n<h2>New</h2>\n<ul>\n<li>Machine health.</li>\n</ul>\n</body>\n</html>\n";

#[test]
fn two_documents_become_one_with_two_headings() {
    let want = "<!doctype html>\n<html lang=\"en\">\n<head>\n<title>Version 0.0.3</title>\n</head>\n<body>\n<h1>Shared Tally changes</h1>\n<h2>Improved</h2>\n<ul>\n<li>Faster wake.</li>\n</ul>\n<h1 style=\"margin-top:24px\">Pro changes</h1>\n<h2>New</h2>\n<ul>\n<li>Machine health.</li>\n</ul>\n</body>\n</html>\n";
    assert_eq!(merge_html(Some(SHARED), Some(PRO)).unwrap(), want);
}

#[test]
fn one_side_passes_through_and_none_or_a_changed_layout_is_an_error() {
    assert_eq!(merge_html(Some(SHARED), None).unwrap(), SHARED);
    assert_eq!(merge_html(None, Some(PRO)).unwrap(), PRO);
    assert!(merge_html(None, None).is_err());
    let no_body = SHARED.replace("<body>\n", "<body class=\"x\">\n");
    assert!(merge_html(Some(&no_body), Some(PRO)).unwrap_err().contains("layout changed"));
    assert!(merge_html(Some(SHARED), Some(&no_body)).unwrap_err().contains("layout changed"));
    let no_h1 = PRO.replace("<h1>Version 0.0.3</h1>\n", "");
    assert!(merge_html(Some(SHARED), Some(&no_h1)).unwrap_err().contains("no <h1>"));
}

#[test]
fn an_item_must_be_unique_linkless_and_carry_what_its_kind_says() {
    let li = "<ul><li>x</li></ul>";
    assert!(judge_item(1, li, 0, Kind::Rendered).is_ok());
    assert!(judge_item(1, "  \n ", 0, Kind::Empty).is_ok());
    assert!(judge_item(0, li, 0, Kind::Rendered).unwrap_err().contains("0 items"));
    assert!(judge_item(2, li, 0, Kind::Rendered).unwrap_err().contains("2 items"));
    assert!(judge_item(1, li, 1, Kind::Rendered).unwrap_err().contains("releaseNotesLink"));
    assert!(judge_item(1, "", 1, Kind::Empty).unwrap_err().contains("releaseNotesLink"));
    assert!(judge_item(1, "<body></body>", 0, Kind::Rendered).unwrap_err().contains("no inline notes"));
    assert!(judge_item(1, li, 0, Kind::Empty).unwrap_err().contains("carries notes"));
}

const SPARKLE_NS: &str = "xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"";

fn feed(items: &str) -> String {
    format!("<?xml version=\"1.0\"?><rss version=\"2.0\" {SPARKLE_NS}><channel>{items}</channel></rss>")
}

fn item(dmg: &str, extra: &str) -> String {
    format!("<item><title>x</title>{extra}<enclosure url=\"https://example.invalid/dl/{dmg}\" length=\"1\" type=\"application/octet-stream\"/></item>")
}

fn check(name: &str, xml: &str, kind: Kind) -> Result<(), String> {
    let p = scratch(name).join("appcast.xml");
    fs::write(&p, xml).unwrap();
    appcast(p.to_str().unwrap(), "Tally-0.0.3.dmg", kind)
}

#[test]
fn the_real_xmllint_reads_the_appcast_the_way_the_judgment_expects() {
    let notes = "<description><![CDATA[<ul><li>x</li></ul>]]></description>";
    let old = item("Tally-0.0.2.dmg", "");
    assert!(check("ok", &feed(&format!("{old}{}", item("Tally-0.0.3.dmg", notes))), Kind::Rendered).is_ok());
    assert!(check("empty", &feed(&format!("{old}{}", item("Tally-0.0.3.dmg", ""))), Kind::Empty).is_ok());
    let link = "<sparkle:releaseNotesLink>https://example.invalid/n.html</sparkle:releaseNotesLink>";
    assert!(check("link", &feed(&item("Tally-0.0.3.dmg", link)), Kind::Rendered).is_err());
    assert!(check("linknotes", &feed(&item("Tally-0.0.3.dmg", &format!("{link}{notes}"))), Kind::Rendered).unwrap_err().contains("releaseNotesLink"));
    let twice = format!("{}{}", item("Tally-0.0.3.dmg", notes), item("Tally-0.0.3.dmg", notes));
    assert!(check("twice", &feed(&twice), Kind::Rendered).unwrap_err().contains("2 items"));
    assert!(check("missing", &feed(&old), Kind::Rendered).unwrap_err().contains("0 items"));
    assert!(check("broken", "<rss><channel><item>", Kind::Rendered).is_err());
    // the enclosure name must match at its end: a longer name that merely contains it is another file
    assert!(check("suffix", &feed(&item("xTally-0.0.3.dmg.bak", notes)), Kind::Rendered).unwrap_err().contains("0 items"));
}

#[test]
fn a_dmg_name_that_could_alter_the_query_is_refused() {
    for bad in ["", "a'b.dmg", "a b.dmg", "a\"b", "../x.dmg"] {
        assert!(appcast("/nonexistent.xml", bad, Kind::Rendered).unwrap_err().contains("unsafe dmg name"), "{bad}");
    }
}

#[test]
fn the_entry_point_maps_failures_to_their_exit_codes() {
    assert_eq!(dispatch(&["notes-bogus"]).unwrap_err().1, 2);
    assert_eq!(dispatch(&["notes-appcast", "x.xml", "Tally-0.0.3.dmg", "bogus"]).unwrap_err().1, 2);
    let (root, _d) = repo("dispatch");
    commit_file(&root, "release-notes/releases.json", r#"{"releases":[{"version":"0.0.3"}]}"#);
    assert!(dispatch(&["notes-ledger", &root, "HEAD", "0.0.3"]).is_ok());
    assert_eq!(dispatch(&["notes-ledger", &root, "HEAD", "0.0.4"]).unwrap_err().1, 1);
    assert_eq!(dispatch(&["notes-ledger", &root, "HEAD~5"]).unwrap_err().1, 2);
}

const FULL: &str = "<!doctype html>\n<html lang=\"en\">\n<head>\n<title>Version 0.0.4</title>\n</head>\n<body>\n<h1>Version 0.0.4</h1>\n<h2>Improved</h2>\n<ul>\n<li>A &amp; B.</li>\n<li>Second.</li>\n</ul>\n<h2>Fixed</h2>\n<ul>\n<li>Third.</li>\n</ul>\n</body>\n</html>\n";

fn seen(lines: &[&str]) -> std::collections::HashSet<String> {
    lines.iter().map(|s| s.to_string()).collect()
}

#[test]
fn seen_items_leave_the_document_and_an_emptied_section_leaves_with_its_heading() {
    let (doc, total, kept) = filter_unseen(FULL, &seen(&["<li>A &amp; B.</li>", "<li>Third.</li>"])).unwrap();
    let want = "<!doctype html>\n<html lang=\"en\">\n<head>\n<title>Version 0.0.4</title>\n</head>\n<body>\n<h1>Version 0.0.4</h1>\n<h2>Improved</h2>\n<ul>\n<li>Second.</li>\n</ul>\n</body>\n</html>\n";
    assert_eq!((doc.as_str(), total, kept), (want, 3, 1));
    // nothing seen: the document comes back byte for byte (the public build's own output must not change)
    assert_eq!(filter_unseen(FULL, &seen(&[])).unwrap(), (FULL.to_string(), 3, 3));
    let (none, total, kept) = filter_unseen(FULL, &seen(&["<li>A &amp; B.</li>", "<li>Second.</li>", "<li>Third.</li>"])).unwrap();
    assert_eq!((total, kept), (3, 0));
    assert!(!none.contains("<h2>") && !none.contains("<ul>") && none.contains("<h1>Version 0.0.4</h1>"));
    // only the whole line counts: a seen title that is a prefix of another leaves the other alone
    assert_eq!(filter_unseen(FULL, &seen(&["<li>Second</li>"])).unwrap().2, 3);
}

#[test]
fn a_changed_layout_is_an_error_never_a_guess() {
    for bad in [
        FULL.replace("<ul>\n<li>Third", "<li>Third").replace("<li>Third.</li>\n</ul>", "<li>Third.</li>"),
        FULL.replace("<li>Second.</li>", "<li>Second.</li> <b>x</b>"),
        FULL.replace("<h1>Version 0.0.4</h1>\n", ""),
        FULL.replace("<body>\n", "<body class=\"x\">\n"),
        FULL.replace("<h2>Fixed</h2>\n<ul>\n<li>Third.</li>\n</ul>\n", "<h2>Fixed</h2>\n<ul>\n</ul>\n"),
        FULL.replace("<h2>Improved</h2>\n<ul>\n<li>A &amp; B.</li>\n<li>Second.</li>\n</ul>\n<h2>Fixed</h2>\n<ul>\n<li>Third.</li>\n</ul>\n", ""),
    ] {
        assert!(filter_unseen(&bad, &seen(&[])).unwrap_err().contains("layout changed"), "{bad}");
    }
}

#[test]
fn titles_are_escaped_the_way_sparkle_html_does() {
    assert_eq!(esc("a&b<c>\"d'e"), "a&amp;b&lt;c&gt;&quot;d&#39;e");
    assert_eq!(esc("plain `code` text."), "plain `code` text.");
}

fn fragments(name: &str, frags: &[(&str, &str)]) -> String {
    let d = scratch(name);
    for (id, title) in frags {
        fs::write(d.join(format!("{id}.json")), format!(r#"{{"schemaVersion":2,"releaseNoteId":"{id}","items":[{{"id":"{id}","title":{}}}]}}"#, serde_json_str(title))).unwrap();
    }
    d.to_str().unwrap().to_string()
}

fn serde_json_str(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}

#[test]
fn the_told_list_names_entries_by_id_and_an_unknown_id_is_an_error() {
    let dir = fragments("told", &[("rn-a", "A & B."), ("rn-b", "Second."), ("rn-c", "Third.")]);
    let told = scratch("told-list").join("told.txt");
    fs::write(&told, "# one-off\n\nrn-a\n  rn-c  \n").unwrap();
    assert_eq!(told_seen(told.to_str().unwrap(), &dir).unwrap(), seen(&["<li>A &amp; B.</li>", "<li>Third.</li>"]));
    fs::write(&told, "rn-a\nrn-gone\n").unwrap();
    assert!(told_seen(told.to_str().unwrap(), &dir).unwrap_err().contains("id 'rn-gone' has no title"));
    assert!(told_seen("/nonexistent/told.txt", &dir).unwrap_err().contains("cannot read"));
    fs::write(&told, "rn-a\n").unwrap();
    assert!(told_seen(told.to_str().unwrap(), "/nonexistent/fragments").is_err());
    fs::write(PathBuf::from(&dir).join("broken.json"), "{").unwrap();
    assert!(told_seen(told.to_str().unwrap(), &dir).unwrap_err().contains("not JSON"));
}

fn versioned(version: &str, desc: &str) -> String {
    let d = if desc.is_empty() { String::new() } else { format!("<description><![CDATA[{desc}]]></description>") };
    format!("<item><title>{version}</title><sparkle:shortVersionString>{version}</sparkle:shortVersionString>{d}</item>")
}

fn feed_file(name: &str, xml: &str) -> String {
    let p = scratch(name).join("appcast.xml");
    fs::write(&p, xml).unwrap();
    p.to_str().unwrap().to_string()
}

#[test]
fn the_feed_gives_the_items_other_versions_showed_and_never_this_versions_own() {
    let old = "<ul>\n<li>Old A.</li>\n</ul>";
    let same = "<ul>\n<li>Own rerun line.</li>\n</ul>";
    let xml = feed("") .replace("</channel>", &format!("{}{}{}</channel>", versioned("0.0.3", same), versioned("0.0.2", old), versioned("0.0.1", "")));
    let p = feed_file("feed-seen", &xml);
    assert_eq!(feed_seen(&p, "0.0.3").unwrap(), seen(&["<li>Old A.</li>"]));
    assert_eq!(feed_seen(&p, "0.0.4").unwrap(), seen(&["<li>Old A.</li>", "<li>Own rerun line.</li>"]));
}

#[test]
fn an_unreadable_or_empty_feed_is_an_error_not_nothing_seen() {
    assert!(feed_seen("/nonexistent/appcast.xml", "0.0.3").is_err());
    assert!(feed_seen(&feed_file("feed-broken", "<rss><channel><item>"), "0.0.3").is_err());
    assert!(feed_seen(&feed_file("feed-zero", &feed("")), "0.0.3").unwrap_err().contains("no <item>"));
    let noversion = feed("<item><title>x</title><description>y</description></item>");
    assert!(feed_seen(&feed_file("feed-nover", &noversion), "0.0.3").unwrap_err().contains("shortVersionString"));
}

#[test]
fn unseen_end_to_end_first_release_next_release_and_rerun() {
    let dir = fragments("e2e-frags", &[("rn-a", "A & B."), ("rn-b", "Second."), ("rn-c", "Third.")]);
    let work = scratch("e2e");
    let (html, told, out) = (work.join("in.html"), work.join("told.txt"), work.join("out.html"));
    fs::write(&html, FULL).unwrap();
    fs::write(&told, "# only what v2 did not carry\nrn-c\n").unwrap();
    let run = |xml: &str, version: &str| unseen(html.to_str().unwrap(), xml, version, told.to_str().unwrap(), &dir, out.to_str().unwrap());
    // first release: no feed, only the told list applies
    assert_eq!(run("-", "0.0.4").unwrap(), (Kind::Rendered, 3, 2));
    assert!(!fs::read_to_string(&out).unwrap().contains("Third."));
    // the previous release already showed everything: nothing is left
    let prev = feed("").replace("</channel>", &format!("{}</channel>", versioned("0.0.3", "<ul>\n<li>A &amp; B.</li>\n<li>Second.</li>\n</ul>")));
    let p = feed_file("e2e-feed", &prev);
    assert_eq!(run(&p, "0.0.4").unwrap(), (Kind::Empty, 3, 0));
    // re-running 0.0.3 after its own item was published but before the tag: that item is not "seen", same result as before publishing
    assert_eq!(run(&p, "0.0.3").unwrap(), (Kind::Rendered, 3, 2));
    // a broken feed or told list stops it, and leaves the old OUT alone
    fs::write(&out, "old").unwrap();
    assert!(run("/nonexistent/appcast.xml", "0.0.4").is_err());
    assert_eq!(fs::read_to_string(&out).unwrap(), "old");
}

#[test]
fn the_entry_point_reports_unseen_failures_as_prerequisites_rc_2() {
    assert_eq!(dispatch(&["notes-unseen", "/nonexistent.html", "-", "0.0.4", "/nonexistent.txt", "/nonexistent", "/nonexistent.out"]).unwrap_err().1, 2);
}
