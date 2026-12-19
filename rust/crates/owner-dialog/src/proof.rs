//! THE PRESS READS THE OWNERSHIP DIALOG BY PROVING IT, NOT BY PARSING IT (B-5936#owner-source-wrap).
//!
//! `proof` takes no value off the screen. It lays out, from what this move already knows (the target
//! `to`, the source `from` when known, the placeholder `another account`), every word the dialog must
//! show from its title to its footer, and the screen must equal that layout, whitespace ignored and
//! case folded, with nothing before the body's last title and nothing after the footer. Each address
//! sits between a fixed word on its left and a fixed word on its right, so an address that wrapped, was
//! truncated or only starts like the expected one cannot stand where the whole one does. The lenient
//! reader (lenient.rs) answers "is it there" for the gates and the minute record and hands over nothing
//! but the stage; this is the only reader that may decide a press.
//!
//! The rules, each one a place a past screen got through:
//!   R1 body     the body starts at the LAST line that opens with a title, and runs to the end.
//!   R2 equality the body is exactly the layout: no word missing, no word extra, no address read.
//!   R3 edge     an address that ends its physical line must sit on a plain-ASCII line that is strictly
//!               narrower than another line of the screen. A pane that cuts instead of wrapping (an
//!               alternate screen resized, not redrawn) leaves the cut line as wide as the widest line.
//!   R4 opening  titles, labels, choice rows and footers start their physical line, so a label word
//!               inside an address is not a label.
//!   R6 source   `Started as`'s value is whole on its own line and the login row starts the next line.
//! Why each stop is a stop is the reason (`Skip`); `Shape` is Claude Code having changed the dialog's
//! words, which is what a person updating the layout needs to see.
//!
//! Not covered: a screen that is cut unevenly (only some lines), a dialog drawn on non-ASCII lines
//! (always a stop), an address that holds a label word at the start of a line and a `to` that holds the
//! same word (needs several coincidences at once), and the placeholder `another account` saying nothing
//! about who the source is: that is the contract's (the 12-01 approval), not the screen's.
//!
//! Written to match, Character for Character, the Swift reader it replaced (TallyCLI, 7c86d74d), so the
//! walk keeps its order: the reason is whichever stop comes first.

use crate::swiftchar::{eq, is_ascii_unit, is_border, is_ws_unit, lower, packed, units, ws_byte};
use crate::Stage;
use memchr::memchr;
use std::sync::OnceLock;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Row {
    Exit,
    Login,
    Copy,
    Confirm,
    Back,
}

/// Why a read stopped without a proof.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Skip {
    NotDialog,
    Target,
    Source,
    NoCopy,
    Shape,
    Cursor,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Proof {
    pub stage: Stage,
    pub rows: Vec<Row>,
    pub cursor: Row,
}

/// A word as its Characters: one buffer and where each one sits, so a move's address costs one allocation.
struct Word {
    buf: String,
    spans: Vec<(u32, u32)>,
}

impl Word {
    fn len(&self) -> usize {
        self.spans.len()
    }

    fn is_empty(&self) -> bool {
        self.spans.is_empty()
    }

    fn ch(&self, i: usize) -> &str {
        let (a, b) = self.spans[i];
        &self.buf[a as usize..b as usize]
    }
}

/// `Array(text.lowercased().filter { !$0.isWhitespace })`.
fn packed_word(text: &str) -> Word {
    let buf = packed(&lower(text));
    let mut at = 0;
    let spans = units(&buf)
        .map(|g| {
            at += g.len();
            ((at - g.len()) as u32, at as u32)
        })
        .collect();
    Word { buf, spans }
}

/// The words 2.1.337 prints, packed.
struct Words {
    ask_title: Word,
    confirm_title: Word,
    kept_note: Word,
    confirm_body: Word,
    placeholder: Word,
    login_label: Word,
    using_label: Word,
    account: Word,
    organization: Word,
    started_as: Word,
    exit: Word,
    change_login: Word,
    copy_to: Word,
    and_continue: Word,
    ask_footer: Word,
    cont: Word,
    go_back: Word,
    cancel_footer: Word,
    question: Word,
}

fn words() -> &'static Words {
    static W: OnceLock<Words> = OnceLock::new();
    W.get_or_init(|| Words {
        ask_title: packed_word("This session belongs to another"),
        confirm_title: packed_word("Copy this session to"),
        kept_note: packed_word(
            "This session has held a conversation from an organization whose policy disables using it outside that organization, so it can\u{2019}t be copied.",
        ),
        confirm_body: packed_word(
            "Continuing this conversation in a new account shares its history, including the files that Claude read, with that account.",
        ),
        placeholder: packed_word("another account"),
        login_label: packed_word("Logged in as"),
        using_label: packed_word("Using"),
        account: packed_word("account"),
        organization: packed_word("organization"),
        started_as: packed_word("Started as"),
        exit: packed_word("Exit Claude Code"),
        change_login: packed_word("Change login"),
        copy_to: packed_word("Copy to"),
        and_continue: packed_word("and continue"),
        ask_footer: packed_word("Enter to confirm \u{b7} Esc to exit"),
        cont: packed_word("Continue"),
        go_back: packed_word("Go Back"),
        cancel_footer: packed_word("Enter to confirm \u{b7} Esc to cancel"),
        question: packed_word("?"),
    })
}

/// Every character of the region with its physical line, and whether it is the first on that line.
struct Screen {
    buf: String,
    spans: Vec<(u32, u32)>,
    line: Vec<u32>,
    opens: Vec<bool>,
}

impl Screen {
    fn new(lines: &[&str]) -> Self {
        let size: usize = lines.iter().map(|l| l.len()).sum();
        let mut s = Screen {
            buf: String::with_capacity(size),
            spans: Vec::with_capacity(size),
            line: Vec::with_capacity(size),
            opens: Vec::with_capacity(size),
        };
        for (n, text) in lines.iter().enumerate() {
            let low = lower(text);
            let mut first = true;
            let mut add = |s: &mut Screen, g: &str| {
                s.spans.push((s.buf.len() as u32, (s.buf.len() + g.len()) as u32));
                s.buf.push_str(g);
                s.line.push(n as u32);
                s.opens.push(first);
                first = false;
            };
            if low.is_ascii() {
                // Every byte is its own Character (a line holds no `\n`, so no `\r\n` pair).
                for i in (0..low.len()).filter(|&i| !ws_byte(low.as_bytes()[i])) {
                    add(&mut s, &low[i..=i]);
                }
            } else {
                for g in units(&low).filter(|g| !is_ws_unit(g)) {
                    add(&mut s, g);
                }
            }
        }
        s
    }

    fn len(&self) -> usize {
        self.spans.len()
    }

    fn ch(&self, i: usize) -> &str {
        let (a, b) = self.spans[i];
        &self.buf[a as usize..b as usize]
    }

    fn has(&self, word: &Word, at: usize) -> bool {
        at + word.len() <= self.len() && (0..word.len()).all(|k| eq(self.ch(at + k), word.ch(k)))
    }

    fn at_cursor(&self, at: usize) -> bool {
        eq(self.ch(at), "\u{276f}")
    }

    /// A title that opens its line (R4), the newest one (R1).
    fn last_title(&self) -> Option<usize> {
        let w = words();
        (0..self.len()).rev().find(|&i| self.opens[i] && (self.has(&w.ask_title, i) || self.has(&w.confirm_title, i)))
    }
}

struct Walk<'a> {
    p: &'a Screen,
    lines: &'a [&'a str],
    widest: usize,
    to: &'a Word,
    at: usize,
    rows: Vec<Row>,
    cursors: Vec<Row>,
}

/// The width of a line with its trailing whitespace off, in Characters.
fn width(line: &str) -> usize {
    if line.is_ascii() {
        return line.bytes().rposition(|b| !ws_byte(b)).map_or(0, |i| i + 1);
    }
    let all: Vec<&str> = units(line).collect();
    all.iter().rposition(|g| !is_ws_unit(g)).map_or(0, |i| i + 1)
}

impl Walk<'_> {
    fn at_word(&self, word: &Word) -> bool {
        self.at < self.p.len() && self.p.opens[self.at] && self.p.has(word, self.at)
    }

    /// A choice row: an optional `❯`, then the word, the whole of it starting a line.
    fn at_row(&self, word: &Word) -> bool {
        if self.at >= self.p.len() || !self.p.opens[self.at] {
            return false;
        }
        self.p.has(word, if self.p.at_cursor(self.at) { self.at + 1 } else { self.at })
    }

    fn word(&mut self, word: &Word) -> Result<(), Skip> {
        if !self.at_word(word) {
            return Err(Skip::Shape);
        }
        self.at += word.len();
        Ok(())
    }

    fn take(&mut self, word: &Word) -> bool {
        if !self.p.has(word, self.at) {
            return false;
        }
        self.at += word.len();
        true
    }

    fn take_row(&mut self, word: &Word, row: Row) {
        if self.p.at_cursor(self.at) {
            self.cursors.push(row);
            self.at += 1;
        }
        self.at += word.len();
        self.rows.push(row);
    }

    /// R3 for the address whose last character is `end`.
    fn edge(&self, end: usize, skip: Skip) -> Result<(), Skip> {
        if cfg!(feature = "mutant-noedge") {
            return Ok(());
        }
        if end + 1 < self.p.len() && self.p.line[end + 1] == self.p.line[end] {
            return Ok(());
        }
        let drawn = self.lines[self.p.line[end] as usize];
        let plain = drawn.is_ascii() || units(drawn).all(|g| is_ascii_unit(g) || eq(g, "\u{276f}"));
        if plain && width(drawn) < self.widest {
            Ok(())
        } else {
            Err(skip)
        }
    }

    /// One cursor, on a row the layout drew.
    fn one_cursor(&self) -> Result<Row, Skip> {
        if self.cursors.len() == 1 { Ok(self.cursors[0]) } else { Err(Skip::Cursor) }
    }

    fn done(&self) -> Result<(), Skip> {
        if self.at == self.p.len() { Ok(()) } else { Err(Skip::Shape) }
    }

    fn ask(&mut self, from: Option<&Word>) -> Result<Proof, Skip> {
        let w = words();
        self.word(&w.ask_title)?;
        if !(self.take(&w.account) || self.take(&w.organization)) {
            return Err(Skip::Shape);
        }
        self.word(&w.started_as)?;
        let started = self.p.line[self.at - 1];
        // Source: the placeholder or the move's own address, followed at once by the login row.
        let login_at = |j: usize| {
            j < self.p.len() && self.p.opens[j] && (self.p.has(&w.login_label, j) || self.p.has(&w.using_label, j))
        };
        let here = self.at;
        let source = std::iter::once(&w.placeholder)
            .chain(from)
            .find(|s| self.p.has(s, here) && login_at(here + s.len()))
            .ok_or(Skip::Source)?;
        let last = self.at + source.len() - 1;
        if self.p.line[self.at] != started || self.p.line[last] != started || self.p.line[last + 1] != started + 1 {
            return Err(Skip::Source);
        }
        // The placeholder is the first candidate, so a `from` spelled like it is never the one matched.
        if !std::ptr::eq(source, &w.placeholder) {
            self.edge(last, Skip::Source)?;
        }
        self.at += source.len();
        self.word(if self.p.has(&w.login_label, self.at) { &w.login_label } else { &w.using_label })?;
        // The login: the move's target, and after it the known note or the Exit row, nothing else.
        if !self.p.has(self.to, self.at) {
            return Err(Skip::Target);
        }
        self.at += self.to.len();
        self.edge(self.at - 1, Skip::Target)?;
        let noted = self.at_word(&w.kept_note);
        if noted {
            self.word(&w.kept_note)?;
        } else if !self.at_row(&w.exit) {
            return Err(Skip::Target);
        }
        if !self.at_row(&w.exit) {
            return Err(Skip::Shape);
        }
        self.take_row(&w.exit, Row::Exit);
        if self.at_row(&w.change_login) {
            self.take_row(&w.change_login, Row::Login);
        }
        if noted || !self.at_row(&w.copy_to) {
            return Err(Skip::NoCopy);
        }
        self.take_row(&w.copy_to, Row::Copy);
        if !self.take(self.to) {
            return Err(Skip::NoCopy);
        }
        self.edge(self.at - 1, Skip::NoCopy)?;
        if !self.take(&w.and_continue) {
            return Err(Skip::NoCopy);
        }
        self.word(&w.ask_footer)?;
        self.done()?;
        Ok(Proof { stage: Stage::Ask, rows: self.rows.clone(), cursor: self.one_cursor()? })
    }

    fn confirm(&mut self) -> Result<Proof, Skip> {
        let w = words();
        self.word(&w.confirm_title)?;
        if !self.take(self.to) {
            return Err(Skip::Target);
        }
        let end = self.at - 1;
        if !self.take(&w.question) {
            return Err(Skip::Target);
        }
        self.edge(end, Skip::Target)?;
        self.word(&w.confirm_body)?;
        let order = if self.at_row(&w.cont) {
            [(&w.cont, Row::Confirm), (&w.go_back, Row::Back)]
        } else {
            [(&w.go_back, Row::Back), (&w.cont, Row::Confirm)]
        };
        for (label, row) in order {
            if !self.at_row(label) {
                return Err(Skip::Shape);
            }
            self.take_row(label, row);
        }
        if self.at_word(&w.cancel_footer) {
            self.word(&w.cancel_footer)?;
        }
        self.done()?;
        Ok(Proof { stage: Stage::Confirm, rows: self.rows.clone(), cursor: self.one_cursor()? })
    }
}

/// Whether this screen is, word for word, the dialog this move should be looking at, and where its
/// cursor is. `Err` carries the reason the walk stops with.
pub fn proof(text: &str, to: &str, from: Option<&str>) -> Result<Proof, Skip> {
    if crate::stage(text).is_none() {
        return Err(Skip::NotDialog);
    }
    let all: Vec<&str> = text.split('\n').collect();
    let start = all.iter().rposition(|l| memchr(0xE2, l.as_bytes()).is_some() && is_border(l)).map_or(0, |i| i + 1);
    let region = &all[start..];
    let screen = Screen::new(region);
    let top = screen.last_title().ok_or(Skip::NotDialog)?;
    let to = packed_word(to);
    if to.is_empty() {
        return Err(Skip::Target);
    }
    let from = from.map(packed_word).filter(|w| !w.is_empty());
    let widest = all.iter().map(|l| width(l)).max().unwrap_or(0);
    let mut walk = Walk { p: &screen, lines: region, widest, to: &to, at: top, rows: vec![], cursors: vec![] };
    if screen.has(&words().confirm_title, top) { walk.confirm() } else { walk.ask(from.as_ref()) }
}
