//! B-5936: the evidence an EMPTY Codex window's self-update reads, through a real PTY child and relay.
//! Each case runs in its own pty. The fixture prints `CASE <name> quiet=<bool> drawn=<bool> human=<bool> card=<..>`;
//! the expected answers are written out here, not computed by the code under test.
use crate::{drain, Child};
use std::time::Duration;

// case -> (the window may be released, a person typed)
const EXPECTED: [(&str, bool, bool); 7] = [
    ("positive", true, false),   // first idle report, composer drawn, no binding file, nothing typed
    ("noidle", false, false),    // composer but Codex never reported idle
    ("halfosc", false, false),   // idle reported, then a report cut off mid-sequence
    ("nocomposer", false, false), // idle reported, no composer on screen
    ("binding", false, false),   // a binding file exists although no observer was built from it
    ("typed", false, true),      // a person typed (the clock is pushed on, so only this holds it)
    ("queued", false, false),    // a line is queued to be typed
];

/// The five fields of the only `CASE <name> quiet=.. drawn=.. human=.. card=..` line, or a reason.
fn parse_case(output: &[u8]) -> Result<[String; 5], String> {
    let text = String::from_utf8_lossy(output);
    let found: Vec<[String; 5]> = text
        .match_indices("CASE ")
        .filter_map(|(at, _)| {
            let t: Vec<&str> = text[at + 5..].split_whitespace().take(5).collect();
            let keys = ["", "quiet=", "drawn=", "human=", "card="];
            (t.len() == 5 && (1..5).all(|i| t[i].starts_with(keys[i]) && t[i].len() > keys[i].len()))
                .then(|| std::array::from_fn(|i| t[i].trim_start_matches(keys[i]).to_string()))
        })
        .collect();
    match found.len() {
        1 => Ok(found.into_iter().next().unwrap()),
        n => Err(format!("{n} CASE lines, tail {:?}", text.chars().rev().take(300).collect::<String>().chars().rev().collect::<String>())),
    }
}

fn judge(case: &str, released: bool, typed: bool, child: &mut Child) -> Result<(), String> {
    if child.open {
        return Err("fixture still running at the deadline".into());
    }
    if child.wait() != 0 {
        return Err(format!("fixture {case} exited non-zero"));
    }
    let [name, quiet, drawn, human, card] = parse_case(&child.output)?;
    if name != case || drawn != "true" {
        return Err(format!("({case}, drawn={drawn})"));
    }
    if (quiet == "true") != released {
        return Err(format!("({case}, released, {quiet})"));
    }
    if (human == "true") != typed {
        return Err(format!("({case}, human, {human})"));
    }
    // every case still reads as idle-ready to the judge except the one that never reported idle
    if (card == "idleReady") != (case != "noidle") {
        return Err(format!("({case}, card, {card})"));
    }
    println!("PASS: empty window \"{case}\": released={quiet} through codexSelfUpdateEvidence");
    Ok(())
}

/// Returns the process exit code: 0 when every case passed.
pub fn run(exe: &str) -> i32 {
    let mut children: Vec<Child> = EXPECTED.iter().map(|(case, _, _)| Child::spawn(&[exe, "--codex-selfupdate-pty-fixture", case])).collect();
    let typed = EXPECTED.iter().position(|(case, _, _)| *case == "typed").unwrap();
    let mut sent = 0;
    // a person types once the typed case has had time to draw, and again later in case the first was early
    drain(&mut children, Duration::from_secs(30), |elapsed, all| {
        if all[typed].open && sent < 2 && elapsed.as_secs_f64() > 1.0 + 2.0 * sent as f64 {
            all[typed].send(b"a");
            sent += 1;
        }
    });
    let mut failed = false;
    for ((case, released, typed), child) in EXPECTED.iter().zip(children.iter_mut()) {
        if let Err(why) = judge(case, *released, *typed, child) {
            failed = true;
            println!("FAIL: empty window \"{case}\": {why}");
        }
    }
    failed as i32
}
