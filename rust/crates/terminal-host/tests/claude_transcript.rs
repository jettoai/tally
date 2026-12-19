//! Which file a report names, checked against the spawn: whole id, config home, one project folder, the
//! right cwd, a plain readable file. A file that is not there yet is `Pending`, never a refusal.

use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use tally_terminal_host::claude_start::transcript::{check, FileState};

const ID: &str = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

struct Root {
    dir: PathBuf,
    home: PathBuf,
    cwd: PathBuf,
}

fn root(name: &str) -> Root {
    let dir = PathBuf::from(format!("/private/tmp/tct-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let (home, cwd) = (dir.join("home"), dir.join("work"));
    std::fs::create_dir_all(home.join("projects/-work")).unwrap();
    std::fs::create_dir_all(&cwd).unwrap();
    Root { dir, home, cwd }
}

fn good_path(r: &Root) -> String {
    format!("{}/projects/-work/{ID}.jsonl", r.home.display())
}

fn run(r: &Root, id: &str, path: &str, cwd: &str) -> tally_terminal_host::claude_start::transcript::Check {
    check(id, path, cwd, &r.cwd, &r.home)
}

#[test]
fn a_report_that_names_this_homes_file_is_accepted_pending_until_the_file_exists() {
    let r = root("ok");
    let p = good_path(&r);
    let c = run(&r, ID, &p, r.cwd.to_str().unwrap());
    assert!((c.id_ok, c.path_ok, c.cwd_ok, c.accepts()) == (true, true, true, true));
    assert_eq!(c.file, FileState::Pending);
    std::fs::write(&p, line(ID)).unwrap();
    assert!(matches!(run(&r, ID, &p, r.cwd.to_str().unwrap()).file, FileState::Readable { .. }));
    // a home reached through a symlinked spelling is the same home
    let alias = r.dir.join("alias");
    symlink(&r.home, &alias).unwrap();
    let via = format!("{}/projects/-work/{ID}.jsonl", alias.display());
    assert!(run(&r, ID, &via, r.cwd.to_str().unwrap()).path_ok);
    let _ = std::fs::remove_dir_all(&r.dir);
}

#[test]
fn each_wrong_part_fails_its_own_check_and_only_that_one() {
    let r = root("bad");
    let cwd = r.cwd.to_str().unwrap().to_string();
    let other_home = r.dir.join("other");
    std::fs::create_dir_all(other_home.join("projects/-work")).unwrap();
    // (id, path, cwd, expected id_ok, path_ok, cwd_ok)
    let rows: Vec<(String, String, String, bool, bool, bool)> = vec![
        // an id that is only a prefix of the file name
        (ID[..8].into(), good_path(&r), cwd.clone(), false, false, true),
        // an id of another conversation than the path's
        ("ffffffff-4e5f-4a6b-8c7d-9e0f1a2b3c4d".into(), good_path(&r), cwd.clone(), true, false, true),
        // another account's home
        (ID.into(), format!("{}/projects/-work/{ID}.jsonl", other_home.display()), cwd.clone(), true, false, true),
        // not under projects, one folder too deep, relative, wrong extension
        (ID.into(), format!("{}/-work/{ID}.jsonl", r.home.display()), cwd.clone(), true, false, true),
        (ID.into(), format!("{}/projects/-work/deeper/{ID}.jsonl", r.home.display()), cwd.clone(), true, false, true),
        (ID.into(), format!("projects/-work/{ID}.jsonl"), cwd.clone(), true, false, true),
        (ID.into(), format!("{}/projects/-work/{ID}.json", r.home.display()), cwd.clone(), true, false, true),
        // an id with a path separator in it
        (format!("../{ID}"), good_path(&r), cwd.clone(), false, false, true),
        // another folder than the one this spawn started in, and a relative cwd
        (ID.into(), good_path(&r), r.dir.to_str().unwrap().into(), true, true, false),
        (ID.into(), good_path(&r), "work".into(), true, true, false),
    ];
    for (id, path, c, id_ok, path_ok, cwd_ok) in rows {
        let got = run(&r, &id, &path, &c);
        assert_eq!((got.id_ok, got.path_ok, got.cwd_ok), (id_ok, path_ok, cwd_ok), "{id} {path} {c}");
        assert!(!got.accepts());
    }
    let _ = std::fs::remove_dir_all(&r.dir);
}

#[test]
fn a_symlink_a_directory_or_a_pipe_is_never_a_transcript() {
    let r = root("kinds");
    let p = good_path(&r);
    let cwd = r.cwd.to_str().unwrap();
    let elsewhere = r.dir.join("real.jsonl");
    std::fs::write(&elsewhere, "{}\n").unwrap();
    symlink(&elsewhere, &p).unwrap();
    assert_eq!(run(&r, ID, &p, cwd).file, FileState::Bad("symlink"));
    std::fs::remove_file(&p).unwrap();
    std::fs::create_dir(&p).unwrap();
    assert_eq!(run(&r, ID, &p, cwd).file, FileState::Bad("not_a_file"));
    std::fs::remove_dir(&p).unwrap();
    let c = std::ffi::CString::new(p.as_str()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
    let got = run(&r, ID, &p, cwd);
    assert_eq!(got.file, FileState::Bad("not_a_file"));
    assert!(!got.accepts());
    let _: &Path = r.dir.as_path();
    let _ = std::fs::remove_dir_all(&r.dir);
}

/// One main-chain record the way Claude Code writes it.
fn line(id: &str) -> String {
    format!("{{\"type\":\"user\",\"sessionId\":\"{id}\",\"isSidechain\":false}}\n")
}

fn state(r: &Root) -> FileState {
    run(r, ID, &good_path(r), r.cwd.to_str().unwrap()).file
}

#[test]
fn a_file_is_readable_only_when_its_own_main_chain_names_the_id() {
    let r = root("chain");
    let p = good_path(&r);
    let other = "ffffffff-4e5f-4a6b-8c7d-9e0f1a2b3c4d";
    for (what, body, want_readable) in [
        ("empty", String::new(), false),
        ("half a line", format!("{{\"sessionId\":\"{ID}\""), false),
        ("another conversation's records only", line(other), false),
        ("a sidechain's record of this id", format!("{{\"sessionId\":\"{ID}\",\"isSidechain\":true}}\n"), false),
        ("an id nested under forkedFrom", format!("{{\"forkedFrom\":{{\"sessionId\":\"{ID}\"}},\"sessionId\":\"{other}\"}}\n"), false),
        ("a parent's records then its own", format!("{}{}", line(other), line(ID)), true),
        ("garbage then its own", format!("not json\n{}", line(ID)), true),
    ] {
        std::fs::write(&p, body).unwrap();
        assert_eq!(matches!(state(&r), FileState::Readable { .. }), want_readable, "{what}");
        if !want_readable {
            assert_eq!(state(&r), FileState::Pending, "{what} waits, never refuses");
        }
    }
    // its own record only near the end of a file bigger than what is read from the start
    let long = format!("{}{}", line(other).repeat(3000), line(ID));
    assert!(long.len() > 128 * 1024);
    std::fs::write(&p, long).unwrap();
    assert!(matches!(state(&r), FileState::Readable { .. }));
    let _ = std::fs::remove_dir_all(&r.dir);
}

#[test]
fn a_project_folder_that_leads_outside_projects_or_a_dotted_spelling_is_out_of_bounds() {
    let r = root("bounds");
    let cwd = r.cwd.to_str().unwrap();
    // the shared projects root is a symlink to a real folder: that contract stays
    let shared = r.dir.join("shared");
    std::fs::create_dir_all(shared.join("-work")).unwrap();
    std::fs::remove_dir_all(r.home.join("projects")).unwrap();
    symlink(&shared, r.home.join("projects")).unwrap();
    std::fs::write(shared.join(format!("-work/{ID}.jsonl")), line(ID)).unwrap();
    assert!(matches!(state(&r), FileState::Readable { .. }));
    // a project folder that is itself a link out of the root is not
    let outside = r.dir.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join(format!("{ID}.jsonl")), line(ID)).unwrap();
    symlink(&outside, shared.join("-escape")).unwrap();
    let escaped = format!("{}/projects/-escape/{ID}.jsonl", r.home.display());
    assert_eq!(run(&r, ID, &escaped, cwd).file, FileState::Bad("outside_projects"));
    assert!(!run(&r, ID, &escaped, cwd).accepts());
    // a `..` spelling of a path that resolves inside a plain (unlinked) home is still refused
    let plain = root("dotted");
    std::fs::write(good_path(&plain), line(ID)).unwrap();
    let spelled = format!("{}/projects/../projects/-work/{ID}.jsonl", plain.home.display());
    assert!(run(&plain, ID, &good_path(&plain), plain.cwd.to_str().unwrap()).accepts(), "the plain spelling is accepted");
    let got = run(&plain, ID, &spelled, plain.cwd.to_str().unwrap());
    assert!(!got.path_ok && !got.accepts(), "{spelled}");
    let _ = std::fs::remove_dir_all(&plain.dir);
    let _ = std::fs::remove_dir_all(&r.dir);
}

#[test]
fn a_file_swapped_for_another_shows_as_another_identity_or_as_nothing() {
    let r = root("swap");
    let p = good_path(&r);
    std::fs::write(&p, line(ID)).unwrap();
    let first = state(&r);
    // replaced by a new file of the same name: a different inode
    let moved = r.dir.join("old.jsonl");
    std::fs::rename(&p, &moved).unwrap();
    std::fs::write(&p, line(ID)).unwrap();
    let second = state(&r);
    assert!(matches!((&first, &second), (FileState::Readable { ino: a, .. }, FileState::Readable { ino: b, .. }) if a != b));
    // replaced by a link, then removed
    std::fs::remove_file(&p).unwrap();
    symlink(&moved, &p).unwrap();
    assert_eq!(state(&r), FileState::Bad("symlink"));
    std::fs::remove_file(&p).unwrap();
    assert_eq!(state(&r), FileState::Pending);
    let _ = std::fs::remove_dir_all(&r.dir);
}
