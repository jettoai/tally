//! The Unicode corpus of tests/supervisor/ownerparitychecks.swift, sampled: what the OLD Swift reader
//! answered on each screen (taken from its output when the differential run dumped them, never from
//! this crate), so the character model stays pinned when the old reader is not around. Per class of
//! rewrite the sample holds up to three screens whose answer the rewrite changed and two it did not,
//! and every account spelling.
//!
//! Each line of `unicode-golden.tsv`: class, changed (1 when the old answer differs from the
//! unrewritten screen's), screen, `to`, `from` (`-` for none; all three hex of the UTF-8), expected.
use std::collections::HashSet;
use tally_owner_dialog::{proof, Proof, Row, Skip, Stage};

fn unhex(s: &str) -> String {
    let bytes: Vec<u8> = (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect();
    String::from_utf8(bytes).unwrap()
}

fn show(r: &Result<Proof, Skip>) -> String {
    let row = |r: &Row| match r {
        Row::Exit => "exit",
        Row::Login => "login",
        Row::Copy => "copy",
        Row::Confirm => "confirm",
        Row::Back => "back",
    };
    match r {
        Ok(p) => format!(
            "ok:{}:{}:{}",
            if p.stage == Stage::Ask { "ask" } else { "confirm" },
            p.rows.iter().map(row).collect::<Vec<_>>().join(","),
            row(&p.cursor)
        ),
        Err(s) => format!(
            "skip:{}",
            match s {
                Skip::NotDialog => "no-dialog",
                Skip::Target => "target-mismatch",
                Skip::Source => "source-mismatch",
                Skip::NoCopy => "no-copy-row",
                Skip::Shape => "unknown-shape",
                Skip::Cursor => "cursor-not-reached",
            }
        ),
    }
}

#[test]
fn the_sampled_screens_read_as_the_old_reader_read_them() {
    let golden = include_str!("unicode-golden.tsv");
    let (mut classes, mut changed, mut wrong) = (HashSet::new(), HashSet::new(), vec![]);
    for line in golden.lines() {
        let f: Vec<&str> = line.split('\t').collect();
        assert_eq!(f.len(), 6, "{line}");
        let (screen, to) = (unhex(f[2]), unhex(f[3]));
        let from = (f[4] != "-").then(|| unhex(f[4]));
        classes.insert(f[0]);
        if f[1] == "1" {
            changed.insert(f[0]);
        }
        let got = show(&proof(&screen, &to, from.as_deref()));
        if got != f[5] {
            wrong.push(format!("{}: want {} got {got}", f[0], f[5]));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    assert!(changed.len() >= 3, "at least three classes hold a screen the rewrite changed: {changed:?}");
    assert!(classes.len() >= 20);
}
