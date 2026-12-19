use super::*;
use tally_testrun::Scratch;

fn put(root: &Path, rel: &str, body: &str) {
    let p = root.join(rel);
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(p, body).unwrap();
}

fn sh(root: &Path, args: &[&str]) {
    let ok = Command::new("git").arg("-C").arg(root).args(["-c", "user.name=t", "-c", "user.email=t@t"]).args(args).status().unwrap().success();
    assert!(ok, "git {args:?}");
}

/// A tiny repo: suites a (names Tally/A.swift, owns tests/a/), b (names TallyCLI/B.swift in tests/b/t.sh, which the script does not name, and
/// bare name and cargo -p tally_x), w (--workspace), z (nothing).
fn repo() -> (Scratch, Vec<String>) {
    let s = Scratch::new().unwrap();
    let r = &s.0;
    put(r, "tests/run-a-tests.sh", "swiftc Tally/A.swift tests/a/main.swift\n");
    put(r, "tests/a/main.swift", "let x = 1\n");
    put(r, "tests/run-b-tests.sh", "cargo test -p tally_x\n");
    put(r, "tests/b/t.sh", "source(\"B.swift\")\n");
    put(r, "tests/run-w-tests.sh", "cargo test --workspace\n");
    put(r, "tests/run-z-tests.sh", "echo hi\n");
    put(r, "rust/crates/x/Cargo.toml", "[package]\nname = \"tally_x\"\n");
    put(r, "rust/crates/y/Cargo.toml", "[package]\nname = \"tally_y\"\n[dependencies]\ntally_x = { path = \"../x\" }\n");
    put(r, "Tally/A.swift", "a\n");
    put(r, "TallyCLI/B.swift", "b\n");
    put(r, "README.md", "r\n");
    sh(r, &["init", "-q", "-b", "main"]);
    sh(r, &["add", "-A"]);
    sh(r, &["commit", "-q", "-m", "base"]);
    let suites = ["a", "b", "w", "z"].iter().map(|n| format!("tests/run-{n}-tests.sh")).collect();
    (s, suites)
}

fn pick(root: &Path, suites: &[String]) -> (Vec<String>, Selection) {
    let base = resolve_base(root, Some("HEAD")).unwrap();
    let sel = select(root, suites, &changed_paths(root, &base).unwrap());
    (sel.to_run(suites).iter().map(|s| suite_name(s)).collect(), sel)
}

#[test]
fn paths_cover_rename_delete_untracked_and_odd_names() {
    let (s, _) = repo();
    let r = &s.0;
    sh(r, &["mv", "Tally/A.swift", "Tally/A2.swift"]);
    fs::remove_file(r.join("README.md")).unwrap();
    put(r, "new file\nwith newline.txt", "u");
    let base = resolve_base(r, Some("HEAD")).unwrap();
    let got = changed_paths(r, &base).unwrap();
    for p in ["Tally/A.swift", "Tally/A2.swift", "README.md", "new file\nwith newline.txt"] {
        assert!(got.iter().any(|g| g == p), "{p} missing from {got:?}");
    }
}

#[test]
fn docs_only_selects_nothing() {
    let (s, suites) = repo();
    put(&s.0, "README.md", "changed\n");
    let (run, sel) = pick(&s.0, &suites);
    assert!(run.is_empty() && sel.full.is_empty() && sel.no_link.len() == 4);
}

#[test]
fn untracked_file_is_seen_and_references_are_followed() {
    let (s, suites) = repo();
    put(&s.0, "Tally/A.swift", "edited\n");
    assert_eq!(pick(&s.0, &suites).0, ["run-a-tests"]);
    sh(&s.0, &["checkout", "-q", "--", "."]);
    put(&s.0, "TallyCLI/B.swift", "edited\n"); // b reaches it only by the bare name in tests/b/t.sh
    assert_eq!(pick(&s.0, &suites).0, ["run-b-tests"]);
}

#[test]
fn same_bare_name_in_another_path_does_not_hit_a_path_token() {
    let (s, suites) = repo();
    put(&s.0, "Other/main.swift", "x\n"); // tests/a/main.swift is named by path in suite a; this is not it
    let (run, sel) = pick(&s.0, &suites);
    assert!(run.len() == 4 && sel.full[0].contains("Other/main.swift"), "{run:?} {:?}", sel.full);
}

#[test]
fn unknown_product_file_and_shared_file_select_everything() {
    let (s, suites) = repo();
    put(&s.0, "Tally/Unnamed.swift", "x\n");
    assert_eq!(pick(&s.0, &suites).0.len(), 4);
    sh(&s.0, &["clean", "-fdq"]);
    put(&s.0, "project.yml", "x\n");
    assert_eq!(pick(&s.0, &suites).0.len(), 4);
}

#[test]
fn crate_change_is_direct_for_p_and_indirect_for_workspace_and_dependents() {
    let (s, suites) = repo();
    put(&s.0, "rust/crates/x/src/lib.rs", "x\n");
    let (run, sel) = pick(&s.0, &suites);
    assert_eq!(run, ["run-b-tests"]);
    assert_eq!(sel.indirect.len(), 1);
    assert!(sel.cargo.unwrap().contains("-p tally_x -p tally_y"));
}

#[test]
fn generated_bindings_alone_run_everything_but_with_a_crate_change_they_do_not() {
    let (s, suites) = repo();
    put(&s.0, "rust/generated/swift/x.swift", "g\n");
    let (run, sel) = pick(&s.0, &suites);
    assert!(run.len() == 4 && sel.full[0].contains("no rust/crates change"), "{:?}", sel.full);
    put(&s.0, "rust/crates/x/src/lib.rs", "x\n");
    let (run, sel) = pick(&s.0, &suites);
    assert!(sel.full.is_empty() && run == ["run-b-tests"], "{run:?} {:?}", sel.full);
}

#[test]
fn an_unnamed_file_under_tests_runs_everything_but_a_note_does_not() {
    let (s, suites) = repo();
    put(&s.0, "tests/lib/x.sh", "echo shared\n"); // a suite could reach it as $(dirname "$0")/lib/x.sh
    let (run, sel) = pick(&s.0, &suites);
    assert!(run.len() == 4 && sel.full[0].contains("tests/lib/x.sh"), "{run:?} {:?}", sel.full);
    sh(&s.0, &["clean", "-fdq"]);
    put(&s.0, "tests/lib/notes.md", "n\n");
    assert!(pick(&s.0, &suites).0.is_empty());
}

#[test]
fn a_file_named_only_by_a_file_the_script_names_is_followed() {
    let (s, _) = repo();
    put(&s.0, "tests/run-c-tests.sh", "bash tests/shared/helper.sh\n");
    put(&s.0, "tests/shared/helper.sh", "cat Tally/C.swift\n");
    put(&s.0, "Tally/C.swift", "c\n");
    sh(&s.0, &["add", "-A"]);
    sh(&s.0, &["commit", "-q", "-m", "c"]);
    put(&s.0, "Tally/C.swift", "edited\n");
    let suites: Vec<String> = ["c", "z"].iter().map(|n| format!("tests/run-{n}-tests.sh")).collect();
    let (run, sel) = pick(&s.0, &suites);
    assert_eq!(run, ["run-c-tests"], "{:?}", sel.full);
    assert_eq!(sel.no_link, ["tests/run-z-tests.sh"]);
}
