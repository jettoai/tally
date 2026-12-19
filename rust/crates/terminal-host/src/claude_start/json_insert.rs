//! Adds one SessionStart handler group to a JSON settings text by inserting bytes, never by parsing
//! and writing the whole value back: big integers, number spellings, key order and spacing the user
//! typed stay as they are. The result is checked against the original before it is returned.
//!
//! A text this cannot place the group in (a comment, a trailing comma, a duplicate key anywhere, a
//! `hooks` that is not an object, a `SessionStart` that is not an array) is refused whole.

use std::ops::Range;

#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    /// Not strict JSON (comments, trailing commas, text after the value) or not an object.
    NotJson,
    /// A key appears twice in one object: which one Claude Code keeps is not ours to guess.
    DuplicateKey,
    /// `hooks` or `hooks.SessionStart` has a type the group cannot join.
    WrongType,
    /// The insertion did not leave the original text intact (a bug here, never expected).
    Unverified,
}

/// A member of an object: its decoded key and the byte range of its value.
struct Member {
    key: String,
    value: Range<usize>,
}

fn skip_ws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && matches!(b[i], b' ' | b'\t' | b'\n' | b'\r') {
        i += 1;
    }
    i
}

/// End of the string starting at `i` (a quote), one past its closing quote.
fn string_end(b: &[u8], mut i: usize) -> usize {
    i += 1;
    while i < b.len() && b[i] != b'"' {
        i += if b[i] == b'\\' { 2 } else { 1 };
    }
    i + 1
}

/// End of the value starting at `i`, in text already known to be strict JSON; sets `dup` when any
/// object inside holds a key twice.
fn value_end(text: &str, i: usize, dup: &mut bool) -> usize {
    let b = text.as_bytes();
    match b[i] {
        b'"' => string_end(b, i),
        b'{' | b'[' => {
            let (open, close) = (b[i], if b[i] == b'{' { b'}' } else { b']' });
            let (mut at, mut seen): (usize, Vec<String>) = (skip_ws(b, i + 1), vec![]);
            while b[at] != close {
                if open == b'{' {
                    let key_end = string_end(b, at);
                    let key: String = serde_json::from_str(&text[at..key_end]).unwrap_or_default();
                    *dup |= seen.contains(&key);
                    seen.push(key);
                    at = skip_ws(b, key_end);
                    at = skip_ws(b, at + 1); // the colon
                }
                at = skip_ws(b, value_end(text, at, dup));
                if b[at] == b',' {
                    at = skip_ws(b, at + 1);
                }
            }
            at + 1
        }
        _ => {
            let mut at = i;
            while at < b.len() && !matches!(b[at], b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                at += 1;
            }
            at
        }
    }
}

/// The members of the object whose value starts at `obj` (its `{`), in order.
fn members(text: &str, obj: usize) -> Vec<Member> {
    let b = text.as_bytes();
    let (mut out, mut at, mut sink) = (vec![], skip_ws(b, obj + 1), false);
    while b[at] != b'}' {
        let key_end = string_end(b, at);
        let key = serde_json::from_str(&text[at..key_end]).unwrap_or_default();
        at = skip_ws(b, skip_ws(b, key_end) + 1);
        let end = value_end(text, at, &mut sink);
        out.push(Member { key, value: at..end });
        at = skip_ws(b, end);
        if b[at] == b',' {
            at = skip_ws(b, at + 1);
        }
    }
    out
}

/// Where a new last member or element goes: right after the last one, or right after the opener.
fn append_point(open: usize, last: Option<&Range<usize>>) -> (usize, bool) {
    last.map_or((open + 1, false), |r| (r.end, true))
}

/// `text` with `group` (a JSON object, as text) added to `hooks.SessionStart`.
pub fn add_session_start_group(text: &str, group: &str) -> Result<String, Refusal> {
    let whole: serde_json::Value = serde_json::from_str(text).map_err(|_| Refusal::NotJson)?;
    if !whole.is_object() {
        return Err(Refusal::NotJson);
    }
    let start = skip_ws(text.as_bytes(), 0);
    let mut dup = false;
    value_end(text, start, &mut dup);
    if dup {
        return Err(Refusal::DuplicateKey);
    }
    let top = members(text, start);
    let (at, comma, piece) = match top.iter().find(|m| m.key == "hooks") {
        None => {
            let (at, comma) = append_point(start, top.last().map(|m| &m.value));
            (at, comma, format!("\"hooks\":{{\"SessionStart\":[{group}]}}"))
        }
        Some(h) => {
            if !whole["hooks"].is_object() {
                return Err(Refusal::WrongType);
            }
            let inner = members(text, h.value.start);
            match inner.iter().find(|m| m.key == "SessionStart") {
                None => {
                    let (at, comma) = append_point(h.value.start, inner.last().map(|m| &m.value));
                    (at, comma, format!("\"SessionStart\":[{group}]"))
                }
                Some(s) => {
                    if !whole["hooks"]["SessionStart"].is_array() {
                        return Err(Refusal::WrongType);
                    }
                    let b = text.as_bytes();
                    let (mut elements, mut at, mut sink) = (vec![], skip_ws(b, s.value.start + 1), false);
                    while b[at] != b']' {
                        let end = value_end(text, at, &mut sink);
                        elements.push(at..end);
                        at = skip_ws(b, end);
                        if b[at] == b',' {
                            at = skip_ws(b, at + 1);
                        }
                    }
                    let (at, comma) = append_point(s.value.start, elements.last());
                    (at, comma, group.to_string())
                }
            }
        }
    };
    let inserted = if comma { format!(",{piece}") } else { piece };
    let result = format!("{}{}{}", &text[..at], inserted, &text[at..]);
    verify(text, &result, at, &inserted, group)?;
    Ok(result)
}

/// The result is the original with one run of bytes added, parses, and holds the group exactly once
/// where it was meant to go.
fn verify(original: &str, result: &str, at: usize, inserted: &str, group: &str) -> Result<(), Refusal> {
    let intact = result.len() == original.len() + inserted.len() && result[..at] == original[..at] && result[at + inserted.len()..] == original[at..];
    let parse = |text: &str| serde_json::from_str::<serde_json::Value>(text).map_err(|_| Refusal::Unverified);
    let group = parse(group)?;
    let count = |v: &serde_json::Value| v["hooks"]["SessionStart"].as_array().map_or(0, |a| a.iter().filter(|g| **g == group).count());
    let (groups, before_groups) = (count(&parse(result)?), count(&parse(original)?));
    if intact && groups == before_groups + 1 { Ok(()) } else { Err(Refusal::Unverified) }
}
