//! Port of `removeStatusLine(in:command:)` (IntegrationsStore.swift): a wrapped registration
//! restores the user's own status line command, a plain one removes the entry, anything else is
//! left alone. The Swift function is the oracle (tests/run-rmparity-tests.sh, settings mode).
use super::settings_hooks::{edit_settings, with, without, ErrorKind};
use crate::json::value::Json;
use std::path::Path;

pub fn remove(file: &Path, command: &str) -> Result<bool, ErrorKind> {
    edit_settings(file, &|settings| {
        let Json::Object(top) = settings else { return Ok(None) };
        let Some(Json::String(registered)) = settings.get("statusLine").and_then(|s| s.get("command")) else {
            return Ok(None);
        };
        if !registered.starts_with(command) {
            return Ok(None);
        }
        let merged = match wrapped_original(registered)? {
            Some(original) => with(
                top,
                "statusLine",
                Json::Object(vec![("type".into(), Json::String("command".into())), ("command".into(), Json::String(original))]),
            ),
            None => without(top, "statusLine"),
        };
        Ok(Some(Json::Object(merged)))
    })
}

/// The user's command inside ` --wrap <base64> `, if the registration carries a decodable one.
fn wrapped_original(registered: &str) -> Result<Option<String>, ErrorKind> {
    let Some((_, rest)) = registered.split_once(" --wrap ") else { return Ok(None) };
    let Some(token) = rest.split(' ').find(|t| !t.is_empty()) else { return Ok(None) };
    Ok(decode_base64(token)?.and_then(|bytes| String::from_utf8(bytes).ok()))
}

/// Foundation's `Data(base64Encoded:)`: standard alphabet, padding required, anything else nil.
/// Its handling of surplus or misplaced `=` follows no rule worth copying (`====` decodes to one
/// byte), so those shapes are refused instead of guessed at.
// ponytail: refuses odd padding, add the measured table if such a token ever shows up in a real file
fn decode_base64(token: &str) -> Result<Option<Vec<u8>>, ErrorKind> {
    let body = token.trim_end_matches('=');
    let pads = token.len() - body.len();
    let value = |b: u8| match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    };
    let Some(sextets) = body.bytes().map(value).collect::<Option<Vec<u8>>>() else { return Ok(None) };
    if pads == 0 && body.len() % 4 != 0 {
        return Ok(None);
    }
    if pads > 2 || (pads > 0 && (body.len() + pads) % 4 != 0) {
        return Err(ErrorKind::Unsupported);
    }
    let (mut out, mut acc, mut bits) = (Vec::new(), 0u32, 0);
    for s in sextets {
        acc = (acc << 6) | u32::from(s);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Ok(Some(out))
}
