//! One pass that yields the parsed value and where every value and key sits in the bytes. It
//! stands in for Foundation's parse plus ClaudeJSONScanner, so it must refuse whatever Foundation
//! refuses: an input this parser cannot read gets no layout and is rendered fresh, the same as in
//! Swift. Strict RFC 8259 grammar; a lone surrogate escape, a control character in a string,
//! invalid UTF-8 and a non-finite number are all refused.
use super::encoding::to_utf8;
use super::foundation::readable;
use super::value::{nfc_key, Json, Number};
use std::collections::hash_map::{Entry, HashMap};
use std::ops::Range;

pub enum Shape {
    Object(Vec<Member>),
    Array(Vec<Source>),
    Scalar,
}

pub struct Member {
    pub key: String,
    pub raw_key: Range<usize>,
    pub value: Source,
}

pub struct Source {
    pub range: Range<usize>,
    pub shape: Shape,
}

pub struct Parsed {
    pub value: Json,
    pub source: Source,
    /// Two keys of one object are equal. The parsed value (last one wins) and the bytes no
    /// longer describe each other, so there is no layout.
    pub has_dup: bool,
}

/// Foundation stops at this nesting depth.
const MAX_DEPTH: usize = 512;

/// The whole document: one value with only whitespace around it.
pub fn parse(bytes: &[u8]) -> Option<Parsed> {
    parse_with(bytes, false)
}

/// The document as `JSONSerialization.jsonObject` reads it, for deciding what a file says (the
/// strict `parse` decides whether its layout can be reused). Measured on macOS 27: a byte order mark
/// selects the text encoding (see `encoding`), one trailing comma before `]` or `}` is accepted, a
/// number must be one Foundation reads (`foundation::readable`), and of two equal keys the FIRST
/// wins (`parse` keeps the last). Everything else is as strict as `parse`.
pub fn parse_foundation(bytes: &[u8]) -> Option<Json> {
    parse_with(&to_utf8(bytes)?, true).map(|p| p.value)
}

fn parse_with(bytes: &[u8], foundation: bool) -> Option<Parsed> {
    std::str::from_utf8(bytes).ok()?;
    let mut p = Parser { bytes, at: 0, has_dup: false, foundation };
    p.space();
    let (value, source) = p.value(0)?;
    p.space();
    (p.at == bytes.len()).then_some(Parsed { value, source, has_dup: p.has_dup })
}

struct Parser<'a> {
    bytes: &'a [u8],
    at: usize,
    has_dup: bool,
    /// Read like Foundation does (see `parse_foundation`).
    foundation: bool,
}

impl Parser<'_> {
    fn space(&mut self) {
        while matches!(self.bytes.get(self.at), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.at += 1;
        }
    }

    fn eat(&mut self, byte: u8) -> bool {
        let hit = self.bytes.get(self.at) == Some(&byte);
        self.at += usize::from(hit);
        hit
    }

    fn value(&mut self, depth: usize) -> Option<(Json, Source)> {
        if depth > MAX_DEPTH {
            return None;
        }
        self.space();
        let start = self.at;
        let scalar = |p: &Parser, json| (json, Source { range: start..p.at, shape: Shape::Scalar });
        match *self.bytes.get(self.at)? {
            b'{' => self.object(depth),
            b'[' => self.array(depth),
            b'"' => {
                let s = self.string()?;
                Some(scalar(self, Json::String(s)))
            }
            b't' => self.literal(b"true", Json::Bool(true)),
            b'f' => self.literal(b"false", Json::Bool(false)),
            b'n' => self.literal(b"null", Json::Null),
            _ => {
                let n = self.number()?;
                Some(scalar(self, Json::Number(n)))
            }
        }
    }

    fn literal(&mut self, word: &[u8], json: Json) -> Option<(Json, Source)> {
        let start = self.at;
        self.bytes[start..].starts_with(word).then_some(())?;
        self.at += word.len();
        Some((json, Source { range: start..self.at, shape: Shape::Scalar }))
    }

    fn object(&mut self, depth: usize) -> Option<(Json, Source)> {
        let start = self.at;
        self.at += 1;
        let mut json: Vec<(String, Json)> = Vec::new();
        let mut at_index: HashMap<String, usize> = HashMap::new();
        let mut members = Vec::new();
        self.space();
        if !self.eat(b'}') {
            loop {
                self.space();
                let raw_start = self.at;
                let key = self.string()?;
                let raw_key = raw_start..self.at;
                self.space();
                self.eat(b':').then_some(())?;
                let (value, source) = self.value(depth + 1)?;
                match at_index.entry(nfc_key(&key)) {
                    Entry::Occupied(slot) => {
                        self.has_dup = true;
                        if !self.foundation {
                            json[*slot.get()].1 = value;
                        }
                    }
                    Entry::Vacant(slot) => {
                        slot.insert(json.len());
                        json.push((key.clone(), value));
                    }
                }
                members.push(Member { key, raw_key, value: source });
                self.space();
                if self.eat(b',') {
                    self.space();
                    if self.foundation && self.eat(b'}') {
                        break;
                    }
                    continue;
                }
                self.eat(b'}').then_some(())?;
                break;
            }
        }
        Some((Json::Object(json), Source { range: start..self.at, shape: Shape::Object(members) }))
    }

    fn array(&mut self, depth: usize) -> Option<(Json, Source)> {
        let start = self.at;
        self.at += 1;
        let mut json = Vec::new();
        let mut sources = Vec::new();
        self.space();
        if !self.eat(b']') {
            loop {
                let (value, source) = self.value(depth + 1)?;
                json.push(value);
                sources.push(source);
                self.space();
                if self.eat(b',') {
                    self.space();
                    if self.foundation && self.eat(b']') {
                        break;
                    }
                    continue;
                }
                self.eat(b']').then_some(())?;
                break;
            }
        }
        Some((Json::Array(json), Source { range: start..self.at, shape: Shape::Array(sources) }))
    }

    fn number(&mut self) -> Option<Number> {
        let start = self.at;
        self.eat(b'-');
        match self.bytes.get(self.at)? {
            b'0' => self.at += 1,
            b'1'..=b'9' => self.digits(),
            _ => return None,
        }
        if self.eat(b'.') {
            let before = self.at;
            self.digits();
            (self.at > before).then_some(())?;
        }
        if self.eat(b'e') || self.eat(b'E') {
            if !self.eat(b'+') {
                self.eat(b'-');
            }
            let before = self.at;
            self.digits();
            (self.at > before).then_some(())?;
        }
        let n = Number::parse(std::str::from_utf8(&self.bytes[start..self.at]).ok()?)?;
        (!self.foundation || readable(&n.raw)).then_some(n)
    }

    fn digits(&mut self) {
        while matches!(self.bytes.get(self.at), Some(b'0'..=b'9')) {
            self.at += 1;
        }
    }

    /// Reads a string literal at `at` and returns its decoded text.
    fn string(&mut self) -> Option<String> {
        self.eat(b'"').then_some(())?;
        let mut out = String::new();
        loop {
            let byte = *self.bytes.get(self.at)?;
            match byte {
                b'"' => {
                    self.at += 1;
                    return Some(out);
                }
                b'\\' => {
                    self.at += 1;
                    let esc = *self.bytes.get(self.at)?;
                    self.at += 1;
                    out.push(match esc {
                        b'"' => '"',
                        b'\\' => '\\',
                        b'/' => '/',
                        b'b' => '\u{08}',
                        b'f' => '\u{0C}',
                        b'n' => '\n',
                        b'r' => '\r',
                        b't' => '\t',
                        b'u' => self.unicode_escape()?,
                        _ => return None,
                    });
                }
                0..=0x1F => return None,
                _ => {
                    // The whole input was checked as UTF-8, so a run of plain bytes is text.
                    let run_start = self.at;
                    while !matches!(self.bytes.get(self.at), None | Some(b'"' | b'\\' | 0..=0x1F)) {
                        self.at += 1;
                    }
                    out.push_str(std::str::from_utf8(&self.bytes[run_start..self.at]).ok()?);
                }
            }
        }
    }

    fn hex4(&mut self) -> Option<u32> {
        let digits = self.bytes.get(self.at..self.at + 4)?;
        self.at += 4;
        digits.iter().try_fold(0u32, |n, d| Some(n * 16 + (*d as char).to_digit(16)?))
    }

    fn unicode_escape(&mut self) -> Option<char> {
        let first = self.hex4()?;
        match first {
            0xD800..=0xDBFF => {
                (self.eat(b'\\') && self.eat(b'u')).then_some(())?;
                let second = self.hex4()?;
                (0xDC00..=0xDFFF).contains(&second).then_some(())?;
                char::from_u32(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00))
            }
            0xDC00..=0xDFFF => None,
            _ => char::from_u32(first),
        }
    }
}
