//! THE LENIENT READER: is the dialog there, and which stage. No text, no account, no row, no cursor
//! comes out of it; the press proves the screen itself (SessionOwnerDialogProof.swift). It serves the
//! two readers whose failure direction is to hold on too much (the screen gates and the 60-second
//! record), so it tolerates a wrapped or reflowed pane on purpose: the title is read on one line with
//! whitespace packed out, the body as one run of packed text across lines.
//!
//! Read only under the last composer border (a line of `─` alone), or the whole screen when there is
//! none: the same words quoted in the conversation have the composer under them.
//!
//! Fast exit: the title needs a `T` byte and the confirmation a `C` byte on its line, and a border needs
//! the `─` lead byte. No Character is canonically equivalent to `T`, `C` or `─` but itself, so a
//! screen without those bytes cannot match, and an ASCII line is matched on bytes without a copy.

use crate::swiftchar::{contains, has_prefix, is_border, is_row, lower, packed, ws_byte};
use crate::Stage;
use memchr::{memchr, memchr_iter};

const TITLE: &str = "Thissessionbelongs";
const TOP: &str = "Copythissessionto";
const CONFIRM_BODY: &str = "Continuing this conversation in a new account shares its history";
const ASK_ANCHORS: [&str; 3] = ["This session belongs to another", "Started as", "Exit Claude Code"];
/// The footer's own words, matched with case folded: 2.1.340 draws `Esc to exit`, 2.1.341 on `esc to exit`.
const ASK_FOOTER: &str = "esctoexit";

/// Whether `needle` (no whitespace) follows `from` in `b` once whitespace bytes are skipped.
fn skip_match(b: &[u8], mut j: usize, needle: &str) -> bool {
    for &n in needle.as_bytes() {
        while j < b.len() && ws_byte(b[j]) {
            j += 1;
        }
        if b.get(j) != Some(&n) {
            return false;
        }
        j += 1;
    }
    true
}

/// `packed(line).contains("Thissessionbelongs")`.
fn has_title(line: &str) -> bool {
    let b = line.as_bytes();
    let Some(first) = memchr(b'T', b) else { return false };
    if line.is_ascii() {
        return skip_match(b, first, TITLE) || memchr_iter(b'T', &b[first + 1..]).any(|i| skip_match(b, first + 1 + i, TITLE));
    }
    contains(&packed(line), TITLE)
}

/// `packed(line).hasPrefix("Copythissessionto")`.
fn starts_top(line: &str) -> bool {
    let b = line.as_bytes();
    if memchr(b'C', b).is_none() {
        return false;
    }
    if line.is_ascii() {
        return skip_match(b, 0, TOP);
    }
    has_prefix(&packed(line), TOP)
}

/// `screenLines(lines, hold: words)` over the lines of `tail`: joined with nothing, whitespace packed out.
fn holds(joined: &str, words: &str) -> bool {
    contains(joined, &words.replace(' ', ""))
}

fn joined_packed(tail: &str) -> String {
    packed(&tail.replace('\n', ""))
}

/// The ownership dialog on this screen, either stage, or `None`.
pub fn stage(text: &str) -> Option<Stage> {
    // Last title line and last confirmation line under the last border, as byte offsets into `text`.
    let (mut top, mut title) = (None, None);
    let mut off = 0;
    for line in text.split('\n') {
        if memchr(0xE2, line.as_bytes()).is_some() && is_border(line) {
            (top, title) = (None, None);
        } else {
            if starts_top(line) {
                top = Some(off);
            }
            if has_title(line) {
                title = Some(off);
            }
        }
        off += line.len() + 1;
    }
    if let Some(at) = top {
        let tail = &text[at..];
        if holds(&joined_packed(tail), CONFIRM_BODY) {
            return tail.split('\n').any(|l| is_row(l, "Go Back")).then_some(Stage::Confirm);
        }
    }
    let body = &text[title?..];
    let joined = joined_packed(body);
    let anchored = ASK_ANCHORS.iter().all(|a| holds(&joined, a))
        && contains(&lower(&joined), ASK_FOOTER)
        && (holds(&joined, "Logged in as") || holds(&joined, "Using"))
        && body.split('\n').any(|l| is_row(l, "Exit Claude Code"));
    anchored.then_some(Stage::Ask)
}
