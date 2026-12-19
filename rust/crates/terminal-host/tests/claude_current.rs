//! The published answer of one supervisor, written and read through the real files: whole or absent,
//! owner-only, no nonce, and trusted only for the supervisor process it names.

use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use tally_terminal_host::claude_start::current::{file, publish, read, revoke, Projection};
use tally_terminal_host::claude_start::peer::Stamp;

const ID: &str = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

fn dir(name: &str) -> PathBuf {
    let d = PathBuf::from(format!("/private/tmp/tcc-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn stamp(pid: u32, start: &str) -> Stamp {
    Stamp { pid, start: start.into() }
}

#[test]
fn a_verified_answer_reads_back_and_a_held_one_reads_as_held() {
    let d = dir("roundtrip");
    let (sup, child) = (stamp(100, "s100"), stamp(200, "s200"));
    publish(&d, &sup, &child, 3, Some((ID, "/h/projects/p/x.jsonl"))).unwrap();
    assert_eq!(read(&d, &sup), Projection::Verified { child: child.clone(), revision: 3, id: ID.into(), path: "/h/projects/p/x.jsonl".into() });
    // a hold replaces the answer; a reader gets "held", never the older one
    publish(&d, &sup, &child, 4, None).unwrap();
    assert_eq!(read(&d, &sup), Projection::Held { revision: 4 });
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn the_record_is_owner_only_and_carries_nothing_but_the_answer() {
    let d = dir("private");
    let sup = stamp(101, "s101");
    publish(&d, &sup, &stamp(201, "s201"), 1, Some((ID, "/h/projects/p/x.jsonl"))).unwrap();
    let f = file(&d, 101);
    assert_eq!(std::fs::metadata(&f).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(f.ends_with("101.claude-current-v1"));
    let text = std::fs::read_to_string(&f).unwrap();
    for banned in ["nonce", "settings", "TALLY_CLAUDE"] {
        assert!(!text.contains(banned), "{banned}");
    }
    // the temp name used while writing is gone
    assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_record_is_trusted_only_for_the_process_that_wrote_it_and_only_when_whole() {
    let d = dir("owner");
    let sup = stamp(102, "s102");
    publish(&d, &sup, &stamp(202, "s202"), 1, Some((ID, "/p"))).unwrap();
    // the same pid reused by another process (another start time) is not the writer
    assert_eq!(read(&d, &stamp(102, "other")), Projection::Absent);
    // torn or foreign contents say nothing
    std::fs::write(file(&d, 102), r#"{"v":1,"supervisor_pid":102"#).unwrap();
    assert_eq!(read(&d, &sup), Projection::Absent);
    std::fs::write(file(&d, 102), r#"{"v":1,"supervisor_pid":102,"supervisor_start":"s102","child_pid":1,"child_start":"c","revision":1,"state":"verified","id":null,"transcript_path":null}"#).unwrap();
    assert_eq!(read(&d, &sup), Projection::Absent, "verified without an id is nothing");
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn revoking_takes_the_answer_away_and_a_missing_one_is_absent() {
    let d = dir("revoke");
    let sup = stamp(103, "s103");
    assert_eq!(read(&d, &sup), Projection::Absent);
    publish(&d, &sup, &stamp(203, "s203"), 1, Some((ID, "/p"))).unwrap();
    revoke(&d, 103);
    assert_eq!(read(&d, &sup), Projection::Absent);
    revoke(&d, 103);
    let _ = std::fs::remove_dir_all(&d);
}
