//! Port of `claudeJSONData` and its writer (Tally/Core/ClaudeJSONFormat.swift). A changed document
//! is written in the file's own layout: every member and element whose value did not change is
//! copied from the original bytes, keys keep their order, keys the edit added go at the end of
//! their object, and only what changed is rendered in Claude Code's style (`JSON.stringify` with
//! two spaces, or the file's own indent unit). Never serialise a user's file with a generic
//! serialiser: it reorders keys, re-escapes `/` and re-indents everything.
use super::scan::{parse, Parsed, Shape, Source};
use super::foundation::{number_serialization, push_string};
use super::value::{index, key_cmp, lookup, nfc_key, values_match, Json};
use std::collections::HashSet;

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    /// The value cannot be written: a number shape Foundation's formatting was not measured for,
    /// or output that does not read back as the value.
    Encoding,
}

/// The bytes to store for `target` (a JSON object), laid out like `original` (the file's bytes
/// before the edit; None or empty for a file that does not exist yet).
///
/// The result is read back and compared with `target` before it is returned. A layout that cannot
/// reproduce the value falls back to a fresh rendering, and one that still cannot is an error.
pub fn render(target: &Json, original: Option<&[u8]>) -> Result<Vec<u8>, Error> {
    #[cfg(feature = "mutant-serde")]
    return Ok(render_serde(target));
    #[allow(unreachable_code)]
    if let Some(bytes) = original.filter(|b| !b.is_empty()) {
        if let Some(layout) = Layout::new(bytes) {
            let mut writer = Writer { original: bytes, indent: &layout.indent, out: Vec::new() };
            writer.out.extend_from_slice(&bytes[..layout.root.range.start]);
            writer.write(target, Some(&layout.old), Some(&layout.root), 0)?;
            writer.out.extend_from_slice(&bytes[layout.root.range.end..]);
            if let Some(out) = verified(tamper(writer.out), target) {
                return Ok(out);
            }
        }
    }
    let mut writer = Writer { original: &[], indent: b"  ", out: Vec::new() };
    writer.write(target, None, None, 0)?;
    writer.out.push(b'\n');
    verified(writer.out, target).ok_or(Error::Encoding)
}

// Test hook: damage the layout attempt so the read-back check has something to catch.
#[cfg(test)]
thread_local!(static DAMAGE_LAYOUT: std::cell::Cell<bool> = const { std::cell::Cell::new(false) });

#[cfg(test)]
fn tamper(mut out: Vec<u8>) -> Vec<u8> {
    if DAMAGE_LAYOUT.with(|d| d.get()) {
        out.extend_from_slice(b"x");
    }
    out
}
#[cfg(not(test))]
fn tamper(out: Vec<u8>) -> Vec<u8> {
    out
}

#[cfg(not(feature = "mutant-noverify"))]
fn verified(out: Vec<u8>, target: &Json) -> Option<Vec<u8>> {
    let back = parse(&out)?;
    values_match(&back.value, target).then_some(out)
}

// Mutation: trust the writer without reading its output back.
#[cfg(feature = "mutant-noverify")]
fn verified(out: Vec<u8>, _target: &Json) -> Option<Vec<u8>> {
    Some(out)
}

/// The original file as a layout. None when there is none: not an object, not readable the way
/// Foundation reads it, trailing garbage, or a duplicate key.
struct Layout {
    old: Json,
    root: Source,
    indent: Vec<u8>,
}

impl Layout {
    fn new(bytes: &[u8]) -> Option<Layout> {
        let Parsed { value, source, has_dup } = parse(bytes)?;
        if has_dup || !matches!(value, Json::Object(_)) {
            return None;
        }
        let indent = indent_unit(bytes, &source).unwrap_or_else(|| b"  ".to_vec());
        Some(Layout { old: value, root: source, indent })
    }
}

/// The whitespace between the newline and the root object's first key.
fn indent_unit(bytes: &[u8], root: &Source) -> Option<Vec<u8>> {
    let Shape::Object(members) = &root.shape else { return None };
    let key_start = members.first()?.raw_key.start;
    let mut start = key_start;
    while start > root.range.start && matches!(bytes[start - 1], b' ' | b'\t') {
        start -= 1;
    }
    (start > 0 && bytes[start - 1] == b'\n' && start < key_start).then(|| bytes[start..key_start].to_vec())
}

struct Writer<'a> {
    original: &'a [u8],
    indent: &'a [u8],
    out: Vec<u8>,
}

impl Writer<'_> {
    /// `old` and `source` always describe the same original value: the parsed one and where its
    /// bytes are. While they match `value`, those bytes are the output.
    fn write(&mut self, value: &Json, old: Option<&Json>, source: Option<&Source>, depth: usize) -> Result<(), Error> {
        if let (Some(old), Some(source)) = (old, source) {
            if values_match(old, value) {
                self.out.extend_from_slice(&self.original[source.range.clone()]);
                return Ok(());
            }
        }
        match value {
            Json::Object(object) => self.object(object, old, source, depth),
            Json::Array(array) => self.array(array, old, source, depth),
            scalar => self.scalar(scalar),
        }
    }

    fn object(&mut self, object: &[(String, Json)], old: Option<&Json>, source: Option<&Source>, depth: usize) -> Result<(), Error> {
        // (key, raw key range in the original, where its value sat, the new value)
        let mut members: Vec<(&str, Option<std::ops::Range<usize>>, Option<&Source>, &Json)> = Vec::new();
        let mut placed = HashSet::new();
        let target = index(object);
        let old_index = match old {
            Some(Json::Object(members)) => Some(index(members)),
            _ => None,
        };
        if let Some(Source { shape: Shape::Object(sourced), .. }) = source {
            for member in sourced {
                if let Some(child) = lookup(&target, &member.key) {
                    members.push((&member.key, Some(member.raw_key.clone()), Some(&member.value), child));
                    placed.insert(nfc_key(&member.key));
                }
            }
        }
        let mut added: Vec<(&str, &Json)> =
            object.iter().map(|(k, v)| (k.as_str(), v)).filter(|(k, _)| !placed.contains(&nfc_key(k))).collect();
        added.sort_by(|a, b| key_cmp(a.0, b.0));
        members.extend(added.into_iter().map(|(k, v)| (k, None, None, v)));
        if members.is_empty() {
            self.out.extend_from_slice(b"{}");
            return Ok(());
        }
        self.out.push(b'{');
        for (index, (key, raw_key, member_source, child)) in members.iter().enumerate() {
            self.out.extend_from_slice(if index == 0 { b"\n" } else { b",\n" });
            self.pad(depth + 1);
            match raw_key {
                Some(range) => self.out.extend_from_slice(&self.original[range.clone()]),
                None => self.string(key),
            }
            self.out.extend_from_slice(b": ");
            self.write(child, old_index.as_ref().and_then(|i| lookup(i, key)), *member_source, depth + 1)?;
        }
        self.out.push(b'\n');
        self.pad(depth);
        self.out.push(b'}');
        Ok(())
    }

    fn array(&mut self, array: &[Json], old: Option<&Json>, source: Option<&Source>, depth: usize) -> Result<(), Error> {
        let old_array: &[Json] = match old {
            Some(Json::Array(a)) => a,
            _ => &[],
        };
        let sources: &[Source] = match source {
            Some(Source { shape: Shape::Array(s), .. }) => s,
            _ => &[],
        };
        let paired = old_array.len().min(sources.len());
        if array.is_empty() {
            self.out.extend_from_slice(b"[]");
            return Ok(());
        }
        let mut used = HashSet::new();
        self.out.push(b'[');
        for (index, element) in array.iter().enumerate() {
            self.out.extend_from_slice(if index == 0 { b"\n" } else { b",\n" });
            self.pad(depth + 1);
            // The element at the same position first, then any earlier one that is equal.
            #[cfg(not(feature = "mutant-array"))]
            let candidates = std::iter::once(index).chain(0..paired);
            // Mutation: only the same position may be reused.
            #[cfg(feature = "mutant-array")]
            let candidates = std::iter::once(index);
            let hit = candidates.into_iter().find(|&c| c < paired && !used.contains(&c) && values_match(&old_array[c], element));
            match hit {
                Some(c) => {
                    used.insert(c);
                    self.out.extend_from_slice(&self.original[sources[c].range.clone()]);
                }
                None => {
                    let at = (index < paired).then_some(index);
                    self.write(element, at.map(|i| &old_array[i]), at.map(|i| &sources[i]), depth + 1)?;
                }
            }
        }
        self.out.push(b'\n');
        self.pad(depth);
        self.out.push(b']');
        Ok(())
    }

    fn pad(&mut self, depth: usize) {
        for _ in 0..depth {
            self.out.extend_from_slice(self.indent);
        }
    }

    fn scalar(&mut self, value: &Json) -> Result<(), Error> {
        match value {
            Json::String(text) => self.string(text),
            Json::Null => self.out.extend_from_slice(b"null"),
            Json::Bool(b) => self.out.extend_from_slice(if *b { b"true" } else { b"false" }),
            // Formatted the way Foundation writes a freshly built number; shapes it did not
            // measure (see foundation.rs) are refused.
            Json::Number(n) => {
                let text = number_serialization(n).map_err(|_| Error::Encoding)?;
                self.out.extend_from_slice(text.as_bytes());
            }
            Json::Object(_) | Json::Array(_) => unreachable!("containers are written by their own arms"),
        }
        Ok(())
    }

    fn string(&mut self, text: &str) {
        push_string(&mut self.out, text, false);
    }
}

// Mutation: rewrite the whole file with a generic serialiser (sorted keys, 2 spaces, `/` kept).
#[cfg(feature = "mutant-serde")]
pub fn render_serde(target: &Json) -> Vec<u8> {
    fn to_serde(j: &Json) -> serde_json::Value {
        match j {
            Json::Null => serde_json::Value::Null,
            Json::Bool(b) => (*b).into(),
            Json::Number(n) => serde_json::from_str(&n.raw).unwrap(),
            Json::String(s) => s.clone().into(),
            Json::Array(a) => a.iter().map(to_serde).collect(),
            Json::Object(o) => o.iter().map(|(k, v)| (k.clone(), to_serde(v))).collect(),
        }
    }
    let mut out = serde_json::to_vec_pretty(&to_serde(target)).unwrap();
    out.push(b'\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn obj(text: &str) -> Json {
        parse(text.as_bytes()).unwrap().value
    }

    #[test]
    fn read_back_check_catches_a_damaged_layout() {
        let original = b"{\n    \"a\": 1,\n    \"b\": 2\n}\n";
        let target = obj("{\"a\":1}");
        DAMAGE_LAYOUT.with(|d| d.set(true));
        let out = render(&target, Some(original));
        DAMAGE_LAYOUT.with(|d| d.set(false));
        // The damaged layout is dropped and the fresh rendering stands in for it.
        assert_eq!(out.unwrap(), b"{\n  \"a\": 1\n}\n");
    }
}
