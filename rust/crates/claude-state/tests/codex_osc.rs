//! OSC 7501 reader: the startup fixture, every split point, and the shapes that must not count.
use claude_state::codex::{Kind, OscParser, Report, Status};

fn decode(s: &str) -> Vec<u8> {
    let mut out = vec![];
    let mut it = s.bytes();
    while let Some(b) = it.next() {
        if b != b'\\' {
            out.push(b);
            continue;
        }
        match it.next() {
            Some(b'e') => out.push(0x1b),
            Some(b'a') => out.push(0x07),
            Some(b'\\') => out.push(b'\\'),
            other => panic!("bad escape {other:?}"),
        }
    }
    out
}

fn show(r: &Report) -> String {
    match r {
        Report::Set { status, id } => {
            let s = match status {
                Status::Idle => "idle".to_string(),
                Status::Working => "working".into(),
                Status::Done => "done".into(),
                Status::Error => "error".into(),
                Status::Blocked(k) => format!("blocked-{}", match k {
                    Kind::Permission => "permission",
                    Kind::Question => "question",
                    Kind::Auth => "auth",
                }),
            };
            match id {
                Some(id) => format!("set:{s}:{id}"),
                None => format!("set:{s}"),
            }
        }
        Report::Clear { id } => format!("clear:{}", id.clone().unwrap_or_default()),
    }
}

fn feed_all(bytes: &[u8]) -> Vec<String> {
    OscParser::default().feed(bytes).iter().map(show).collect()
}

fn fixture() -> Vec<(String, Vec<u8>, Vec<String>)> {
    let text = include_str!("fixtures/codex/startup.tsv");
    let rows: Vec<_> = text
        .lines()
        .filter(|l| !l.starts_with('#') && !l.is_empty())
        .map(|l| {
            let c: Vec<_> = l.split('\t').collect();
            assert_eq!(c.len(), 3, "{l}");
            let expected = c[2].split(';').map(str::to_string).collect();
            (c[0].to_string(), decode(c[1]), expected)
        })
        .collect();
    assert!(rows.iter().any(|r| r.0 == "sampled") && rows.iter().any(|r| r.0 == "source-derived"));
    rows
}

#[test]
fn startup_fixture_reads_as_listed() {
    for (source, bytes, expected) in fixture() {
        assert_eq!(feed_all(&bytes), expected, "{source}: {bytes:?}");
    }
}

#[test]
fn every_split_point_reads_the_same() {
    for (_, bytes, expected) in fixture() {
        for cut in 0..=bytes.len() {
            let mut p = OscParser::default();
            let mut got: Vec<String> = p.feed(&bytes[..cut]).iter().map(show).collect();
            got.extend(p.feed(&bytes[cut..]).iter().map(show));
            assert_eq!(got, expected, "cut at {cut} of {bytes:?}");
        }
    }
}

#[test]
fn byte_at_a_time_reads_the_same() {
    let all: Vec<u8> = fixture().into_iter().flat_map(|r| r.1).collect();
    let expected: Vec<String> = fixture().into_iter().flat_map(|r| r.2).collect();
    let mut p = OscParser::default();
    let got: Vec<String> = all.iter().flat_map(|b| p.feed(&[*b])).map(|r| show(&r)).collect();
    assert_eq!(got, expected);
}

#[test]
fn bel_terminates_like_st() {
    assert_eq!(feed_all(b"\x1b]7501;state=idle:app=codex\x07"), ["set:idle"]);
}

/// Plain text, other control strings and other OSC numbers carrying the same characters are not reports.
#[test]
fn lookalikes_do_not_count() {
    let report = "]7501;state=blocked:app=codex:kind=permission:id=startup/trust";
    let cases: Vec<(&str, Vec<u8>)> = vec![
        ("plain text without ESC", report.as_bytes().to_vec()),
        ("inside a DCS", [&b"\x1bP"[..], b"\x1b", report.as_bytes(), b"\x1b\\"].concat()),
        ("inside an APC", [&b"\x1b_"[..], b"\x1b", report.as_bytes(), b"\x1b\\"].concat()),
        ("another OSC number", b"\x1b]0;state=idle:app=codex\x1b\\".to_vec()),
        ("7501 prefix glued on", b"\x1b]17501;state=idle:app=codex\x1b\\".to_vec()),
        ("other app", b"\x1b]7501;state=idle:app=other\x1b\\".to_vec()),
        ("no app", b"\x1b]7501;state=idle\x1b\\".to_vec()),
        ("unknown state", b"\x1b]7501;state=sleeping:app=codex\x1b\\".to_vec()),
        ("blocked without kind", b"\x1b]7501;state=blocked:app=codex\x1b\\".to_vec()),
        ("blocked with unknown kind", b"\x1b]7501;state=blocked:app=codex:kind=other\x1b\\".to_vec()),
        ("cancelled by CAN", b"\x1b]7501;state=idle:app=codex\x18\x1b\\".to_vec()),
        ("cut by another ESC", b"\x1b]7501;state=idle:app=codex\x1b[0m".to_vec()),
        ("never terminated", b"\x1b]7501;state=idle:app=codex".to_vec()),
    ];
    for (name, bytes) in cases {
        assert_eq!(feed_all(&bytes), Vec::<String>::new(), "{name}");
    }
}

#[test]
fn an_oversized_body_is_dropped_and_the_next_report_still_reads() {
    let mut bytes = b"\x1b]7501;state=idle:app=codex:id=".to_vec();
    bytes.extend(std::iter::repeat_n(b'x', 10_000));
    bytes.extend(b"\x1b\\\x1b]7501;state=working:app=codex\x1b\\");
    assert_eq!(feed_all(&bytes), ["set:working"]);
}

#[test]
fn a_foreign_string_does_not_swallow_the_report_after_it() {
    let bytes = b"\x1bPq\x1b]7501;state=idle:app=codex\x1b\\\x1b]7501;state=working:app=codex\x1b\\";
    assert_eq!(feed_all(bytes), ["set:working"]);
}
