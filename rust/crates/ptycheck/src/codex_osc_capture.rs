//! Sampling tool: runs one Codex of your own in a pty, asks it for an action that needs approval, answers
//! the dialog, and prints only the OSC 7501 sequences it wrote (nothing else of its output is kept).
//! `tally-ptycheck codex-osc-capture <codex binary> <work dir> <prompt>`
use crate::{drain, Child};
use std::time::Duration;

/// Every `ESC ] 7501 ; ... ESC \` in `bytes`, in order, with ESC shown as `\e` and BEL as `\a`.
pub fn sequences(bytes: &[u8]) -> Vec<String> {
    let (head, mut out, mut at) = (b"\x1b]7501;", vec![], 0);
    while let Some(i) = bytes[at..].windows(head.len()).position(|w| w == head) {
        let start = at + i;
        let Some(len) = bytes[start..].windows(2).position(|w| w == b"\x1b\\") else { break };
        let seq = &bytes[start..start + len + 2];
        out.push(String::from_utf8_lossy(seq).replace('\x1b', "\\e").replace('\x07', "\\a"));
        at = start + len + 2;
    }
    out
}

pub fn run(codex: &str, dir: &str, prompt: &str) -> i32 {
    std::env::set_current_dir(dir).expect("work dir");
    let argv = [codex, "-c", "check_for_update_on_startup=false", "-a", "on-request", "-s", "read-only", "--no-alt-screen"];
    let mut children = vec![Child::spawn(&argv)];
    let (mut stage, mut seen_blocked_at, mut base) = (0, None::<f64>, 0);
    drain(&mut children, Duration::from_secs(150), |t, all| {
        let t = t.as_secs_f64();
        let blocked = || sequences(&all[0].output).iter().filter(|s| s.contains("state=blocked")).count();
        match stage {
            // the trust dialog for the new directory: take its default answer
            0 if t > 8.0 => { all[0].send(b"\r"); stage = 1 }
            1 if t > 14.0 => { base = blocked(); all[0].send(prompt.as_bytes()); stage = 2 }
            2 if t > 15.0 => { all[0].send(b"\r"); stage = 3 }
            // the approval dialog is the first blocked report after the prompt went in
            3 if blocked() > base && seen_blocked_at.is_none() => seen_blocked_at = Some(t),
            3 if seen_blocked_at.is_some_and(|s| t > s + 4.0) => { all[0].send(b"n"); stage = 4; seen_blocked_at = Some(t) }
            4 if seen_blocked_at.is_some_and(|s| t > s + 5.0) => { all[0].send(b"\x03"); stage = 5; seen_blocked_at = Some(t) }
            5 if seen_blocked_at.is_some_and(|s| t > s + 2.0) => { all[0].send(b"\x03"); stage = 6 }
            _ => {}
        }
    });
    for s in sequences(&children[0].output) {
        println!("{s}");
    }
    eprintln!("final stage {stage}, {} bytes read", children[0].output.len());
    i32::from(stage < 4)
}
