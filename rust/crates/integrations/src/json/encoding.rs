//! The text encodings `JSONSerialization` reads, as far as this port follows them (measured on
//! macOS 27, tests/rmparity/fixtures/foundation_read): UTF-8, with or without a byte order mark,
//! and text that starts with a UTF-16LE, UTF-16BE or UTF-32BE mark, strictly decoded (an odd or
//! truncated unit, a lone surrogate or a scalar above U+10FFFF is an error). Foundation also
//! detects UTF-16 and UTF-32 without a mark; those are refused here, the one known gap. A UTF-32LE
//! mark (FF FE 00 00) is refused as Foundation does, never read as UTF-16LE plus a NUL.
use std::borrow::Cow;

/// The document as UTF-8 bytes, or None when Foundation does not read it as text. Invalid UTF-8
/// passes through; the parser checks it.
pub fn to_utf8(bytes: &[u8]) -> Option<Cow<'_, [u8]>> {
    if let Some(rest) = bytes.strip_prefix(b"\xEF\xBB\xBF") {
        return Some(Cow::Borrowed(rest));
    }
    let text = if bytes.starts_with(b"\xFF\xFE\x00\x00") {
        return None;
    } else if let Some(rest) = bytes.strip_prefix(b"\x00\x00\xFE\xFF") {
        let (units, tail) = rest.as_chunks::<4>();
        if !tail.is_empty() {
            return None;
        }
        units.iter().map(|u| char::from_u32(u32::from_be_bytes(*u))).collect::<Option<String>>()?
    } else if let Some(rest) = bytes.strip_prefix(b"\xFF\xFE") {
        utf16(rest, u16::from_le_bytes)?
    } else if let Some(rest) = bytes.strip_prefix(b"\xFE\xFF") {
        utf16(rest, u16::from_be_bytes)?
    } else {
        return Some(Cow::Borrowed(bytes));
    };
    Some(Cow::Owned(text.into_bytes()))
}

fn utf16(bytes: &[u8], unit: fn([u8; 2]) -> u16) -> Option<String> {
    let (units, tail) = bytes.as_chunks::<2>();
    if !tail.is_empty() {
        return None;
    }
    char::decode_utf16(units.iter().map(|u| unit(*u))).collect::<Result<String, _>>().ok()
}
