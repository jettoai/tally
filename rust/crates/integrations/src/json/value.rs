//! The JSON value type and the equality rules of `claudeJSONValuesMatch` (ClaudeJSONFormat.swift).
use std::cmp::Ordering;
use std::collections::HashMap;
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone)]
pub enum NumKind {
    Int(i128),
    Float(f64),
}

/// A number keeps its source text; only a freshly rendered number is formatted.
#[derive(Debug, Clone)]
pub struct Number {
    pub raw: String,
    pub kind: NumKind,
}

impl Number {
    /// None for text that is not a finite JSON number.
    pub fn parse(raw: &str) -> Option<Number> {
        let integral = !raw.contains(['.', 'e', 'E']);
        let kind = match (integral, raw.parse::<i128>()) {
            // Foundation hands integers beyond 64 bits back as doubles.
            (true, Ok(n)) if i64::try_from(n).is_ok() || u64::try_from(n).is_ok() => NumKind::Int(n),
            _ => {
                let f: f64 = raw.parse().ok()?;
                if !f.is_finite() {
                    return None;
                }
                NumKind::Float(f)
            }
        };
        Some(Number { raw: raw.to_string(), kind })
    }

    fn same(&self, other: &Number) -> bool {
        match (&self.kind, &other.kind) {
            (NumKind::Int(a), NumKind::Int(b)) => a == b,
            (a, b) => as_f64(a) == as_f64(b),
        }
    }
}

fn as_f64(kind: &NumKind) -> f64 {
    match kind {
        NumKind::Int(n) => *n as f64,
        NumKind::Float(f) => *f,
    }
}

#[derive(Debug, Clone)]
pub enum Json {
    Null,
    Bool(bool),
    Number(Number),
    String(String),
    Array(Vec<Json>),
    /// Members in source order. Keys are unique under `key_eq`.
    Object(Vec<(String, Json)>),
}

/// Swift `String ==`: canonical equivalence, which is equality of the NFC forms.
pub fn key_eq(a: &str, b: &str) -> bool {
    a == b || !(a.is_ascii() && b.is_ascii()) && a.nfc().eq(b.nfc())
}

/// Swift `String <`: NFC scalars compared in order.
pub fn key_cmp(a: &str, b: &str) -> Ordering {
    a.nfc().cmp(b.nfc())
}

pub fn nfc_key(a: &str) -> String {
    a.nfc().collect()
}

/// Members by NFC key, for lookups that would otherwise rescan the object once per key.
pub type Index<'a> = HashMap<String, &'a Json>;

pub fn index(members: &[(String, Json)]) -> Index<'_> {
    members.iter().map(|(k, v)| (nfc_key(k), v)).collect()
}

pub fn lookup<'a>(index: &Index<'a>, key: &str) -> Option<&'a Json> {
    index.get(&nfc_key(key)).copied()
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(members) => members.iter().find(|(k, _)| key_eq(k, key)).map(|(_, v)| v),
            _ => None,
        }
    }
}

/// Strict equality: `true` and `1` differ, strings compare scalar by scalar, object key order
/// does not matter.
pub fn values_match(one: &Json, other: &Json) -> bool {
    match (one, other) {
        (Json::Object(a), Json::Object(b)) => {
            let b_index = index(b);
            a.len() == b.len() && a.iter().all(|(k, v)| lookup(&b_index, k).is_some_and(|w| values_match(v, w)))
        }
        (Json::Array(a), Json::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(x, y)| values_match(x, y))
        }
        (Json::String(a), Json::String(b)) => a == b,
        (Json::Number(a), Json::Number(b)) => a.same(b),
        (Json::Bool(a), Json::Bool(b)) => a == b,
        (Json::Null, Json::Null) => true,
        _ => false,
    }
}
