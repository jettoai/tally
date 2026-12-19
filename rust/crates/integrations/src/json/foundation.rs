//! The ways the app writes its own JSON files through Foundation, measured against the real
//! thing on macOS 27 (tests/run-rmparity-tests.sh compares byte for byte):
//!
//!  * `PrettySerialization`: `JSONSerialization` with `[.prettyPrinted, .sortedKeys]`
//!    (`.claude.json`, Codex `hooks.json`, the old `manifest.json`).
//!  * `CompactSerialization`: `JSONSerialization` with `[.sortedKeys, .withoutEscapingSlashes]`
//!    (Harness tools registration).
//!  * `PrettyEncoder`: `JSONEncoder` with `[.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]`
//!    (Harness receipts).
//!
//! A shape that was not measured is refused with `Unsupported` rather than guessed; the refusals
//! are the named blind spots in tests/rmparity/BLINDSPOTS.md.
use super::value::{Json, Number};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    PrettySerialization,
    CompactSerialization,
    PrettyEncoder,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Unsupported(pub &'static str);

pub fn write(value: &Json, style: Style) -> Result<Vec<u8>, Unsupported> {
    let mut out = Vec::new();
    node(value, style, 0, &mut out)?;
    Ok(out)
}

fn node(value: &Json, style: Style, depth: usize, out: &mut Vec<u8>) -> Result<(), Unsupported> {
    let pretty = style != Style::CompactSerialization;
    match value {
        Json::Null => out.extend_from_slice(b"null"),
        Json::Bool(b) => out.extend_from_slice(if *b { b"true" } else { b"false" }),
        Json::Number(n) => out.extend_from_slice(number(n, style)?.as_bytes()),
        Json::String(s) => push_string(out, s, style == Style::PrettySerialization),
        Json::Array(items) => {
            container(out, b'[', b']', pretty, depth, items.len(), |out, i| node(&items[i], style, depth + 1, out))?
        }
        Json::Object(members) => {
            let order = sorted_keys(members, style)?;
            container(out, b'{', b'}', pretty, depth, members.len(), |out, i| {
                let (key, value) = &members[order[i]];
                push_string(out, key, style == Style::PrettySerialization);
                out.extend_from_slice(if pretty { b" : " } else { b":" });
                node(value, style, depth + 1, out)
            })?
        }
    }
    Ok(())
}

/// Pretty containers put every member on its own line, two spaces per level; an empty one keeps a
/// blank line inside (`[`, empty line, indent, `]`). Compact ones have no whitespace at all.
fn container(
    out: &mut Vec<u8>,
    open: u8,
    close: u8,
    pretty: bool,
    depth: usize,
    count: usize,
    mut member: impl FnMut(&mut Vec<u8>, usize) -> Result<(), Unsupported>,
) -> Result<(), Unsupported> {
    let pad = |out: &mut Vec<u8>, n: usize| out.extend(std::iter::repeat_n(b' ', 2 * n));
    out.push(open);
    if pretty {
        out.push(b'\n');
        if count == 0 {
            out.push(b'\n');
        }
    }
    for i in 0..count {
        if i > 0 {
            out.extend_from_slice(if pretty { b",\n" } else { b"," });
        }
        if pretty {
            pad(out, depth + 1);
        }
        member(out, i)?;
    }
    if pretty {
        if count > 0 {
            out.push(b'\n');
        }
        pad(out, depth);
    }
    out.push(close);
    Ok(())
}

/// `JSON.stringify`'s escaping (quote, backslash, control characters), plus `\/` when asked.
pub fn push_string(out: &mut Vec<u8>, text: &str, escape_slash: bool) {
    out.push(b'"');
    for c in text.chars() {
        match c {
            '"' => out.extend_from_slice(b"\\\""),
            '\\' => out.extend_from_slice(b"\\\\"),
            '/' if escape_slash => out.extend_from_slice(b"\\/"),
            '\u{08}' => out.extend_from_slice(b"\\b"),
            '\u{0C}' => out.extend_from_slice(b"\\f"),
            '\n' => out.extend_from_slice(b"\\n"),
            '\r' => out.extend_from_slice(b"\\r"),
            '\t' => out.extend_from_slice(b"\\t"),
            c if (c as u32) < 0x20 => out.extend_from_slice(format!("\\u{:04x}", c as u32).as_bytes()),
            c => {
                let mut buf = [0u8; 4];
                out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
            }
        }
    }
    out.push(b'"');
}

// ---- key order -------------------------------------------------------------------------------

/// Member indexes in the order the style writes them. `JSONEncoder` orders by Unicode scalar (no
/// normalisation, measured). `JSONSerialization` orders with CoreFoundation's string comparison:
/// the option set below and the `en_US` locale were found by trying every combination of the
/// compare flags against Foundation's own `.sortedKeys` output on 70 mixed keys (ASCII, Chinese
/// paths, kana, accents, full width, emoji, `a1`/`a01`/`a10`); Foundation's order does not follow
/// the user's locale (checked with sv_SE, ja_JP, tr_TR, de_DE). Off macOS there is no such
/// comparison to call, so those styles are refused.
fn sorted_keys(members: &[(String, Json)], style: Style) -> Result<Vec<usize>, Unsupported> {
    let mut order: Vec<usize> = (0..members.len()).collect();
    // Mutation: order every style by Unicode scalar, as `JSONEncoder` does.
    #[cfg(feature = "mutant-ordinal")]
    let ordinal = true;
    #[cfg(not(feature = "mutant-ordinal"))]
    let ordinal = style == Style::PrettyEncoder;
    if ordinal {
        order.sort_by(|&a, &b| members[a].0.cmp(&members[b].0));
        return Ok(order);
    }
    let keys: Vec<&str> = members.iter().map(|(k, _)| k.as_str()).collect();
    collation::sort(&keys).ok_or(Unsupported("sortedKeys needs CoreFoundation's string comparison (macOS)"))
}

#[cfg(target_os = "macos")]
mod collation {
    use std::ffi::c_void;

    #[repr(C)]
    struct CFRange {
        location: isize,
        length: isize,
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithBytes(alloc: *const c_void, bytes: *const u8, len: isize, encoding: u32, external: u8) -> *const c_void;
        fn CFStringGetLength(s: *const c_void) -> isize;
        fn CFLocaleCreate(alloc: *const c_void, identifier: *const c_void) -> *const c_void;
        fn CFStringCompareWithOptionsAndLocale(a: *const c_void, b: *const c_void, range: CFRange, options: usize, locale: *const c_void) -> isize;
        fn CFRelease(object: *const c_void);
    }

    const UTF8: u32 = 0x0800_0100;
    /// kCFCompareCaseInsensitive | kCFCompareNonliteral | kCFCompareNumerically |
    /// kCFCompareForcedOrdering. Eight option sets agree with Foundation on the 70 test keys
    /// (kCFCompareLocalized, DiacriticInsensitive and WidthInsensitive change nothing there); only
    /// the ones with case-insensitive reproduce Foundation's unstable results on keys such as
    /// `a4\u{ff5e}0\u{ff35}@=`, where its comparison is not a total order.
    const OPTIONS: usize = 1 | 16 | 64 | 512;
    const WINDOW: usize = 64;

    fn string(text: &str) -> *const c_void {
        // SAFETY: the pointer and length describe `text`; CF copies the bytes.
        unsafe { CFStringCreateWithBytes(std::ptr::null(), text.as_ptr(), text.len() as isize, UTF8, 0) }
    }

    /// Indexes of `keys` in Foundation's `.sortedKeys` order. None when CF could not make the
    /// strings, or when the comparison is not a total order on these keys (two keys compare equal,
    /// or a pair disagrees with the sorted order): Foundation then orders them by the dictionary's
    /// random enumeration order and there is no single answer to match.
    pub fn sort(keys: &[&str]) -> Option<Vec<usize>> {
        let cf: Vec<*const c_void> = keys.iter().map(|k| string(k)).collect();
        let locale_name = string("en_US");
        // SAFETY: `locale_name` is a live CFString.
        let locale = unsafe { CFLocaleCreate(std::ptr::null(), locale_name) };
        let usable = !locale.is_null() && cf.iter().all(|s| !s.is_null());
        let compare = |a: usize, b: usize| -> isize {
            // SAFETY: both strings and the locale are live CF objects until released below.
            unsafe {
                CFStringCompareWithOptionsAndLocale(cf[a], cf[b], CFRange { location: 0, length: CFStringGetLength(cf[a]) }, OPTIONS, locale)
            }
        };
        let mut order: Vec<usize> = (0..keys.len()).collect();
        let mut total = usable;
        if usable {
            // `sort_by` may panic when the comparison is not a total order; that is the same
            // "no single answer" case, and the CF objects below must still be released.
            let sorted = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                order.sort_by(|&a, &b| compare(a, b).cmp(&0));
            }));
            total = sorted.is_ok();
        }
        if total {
            // Only keys that sort near each other can form a loop, so each is checked against the
            // next WINDOW in the sorted order (all of them when there are fewer keys than that).
            total = order.iter().enumerate().all(|(i, &a)| {
                order[i + 1..(i + 1 + WINDOW).min(order.len())].iter().all(|&b| compare(a, b) < 0 && compare(b, a) > 0)
            });
        }
        // SAFETY: each non-null object was created above and is released once.
        unsafe {
            cf.iter().filter(|s| !s.is_null()).for_each(|s| CFRelease(*s));
            if !locale.is_null() {
                CFRelease(locale);
            }
            if !locale_name.is_null() {
                CFRelease(locale_name);
            }
        }
        total.then_some(order)
    }
}

#[cfg(not(target_os = "macos"))]
mod collation {
    pub fn sort(_: &[&str]) -> Option<Vec<usize>> {
        None
    }
}

// ---- numbers ---------------------------------------------------------------------------------

fn number(n: &Number, style: Style) -> Result<String, Unsupported> {
    if style == Style::PrettyEncoder { number_encoder(n) } else { number_serialization(n) }
}

/// How Foundation reads number text: integer text that fits 64 bits is an integer, other text
/// with at most 17 digits (leading zeros of the integer part excluded) is a double, and anything
/// longer is a decimal that `JSONSerialization` prints back as written.
enum Class<'a> {
    Integer(String),
    Double(f64),
    Decimal { negative: bool, int_part: &'a str, frac: &'a str, exp: i32 },
}

fn classify(raw: &str) -> Result<Class<'_>, Unsupported> {
    let (negative, body) = raw.strip_prefix('-').map_or((false, raw), |b| (true, b));
    let (mantissa, exp) = match body.split_once(['e', 'E']) {
        // Foundation refuses exponent text longer than 4 characters, sign included (`e-1000`,
        // `e00005`, `e+0005`; measured), so a longer one is refused here. That also keeps the
        // value inside i32, where reading it as 0 would write the wrong number.
        Some((m, e)) if e.len() <= 4 => (m, e.parse::<i32>().map_err(|_| Unsupported("exponent out of range"))?),
        Some(_) => return Err(Unsupported("exponent text too long")),
        None => (body, 0),
    };
    let (int_part, frac) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    if !raw.contains(['.', 'e', 'E']) {
        if let Ok(i) = raw.parse::<i64>() {
            return Ok(Class::Integer(i.to_string()));
        }
        if let Ok(u) = raw.parse::<u64>() {
            return Ok(Class::Integer(u.to_string()));
        }
    } else if int_part.trim_start_matches('0').len() + frac.len() <= 17 {
        return Ok(Class::Double(raw.parse().map_err(|_| Unsupported("number"))?));
    }
    if !decimal_readable(int_part, frac, exp) {
        return Err(Unsupported("decimal Foundation does not read"));
    }
    Ok(Class::Decimal { negative, int_part, frac, exp })
}

/// Whether `JSONSerialization` reads this number text at all. The scanner in Foundation mode asks it
/// for every number, so a document Foundation rejects is not read here either.
pub fn readable(raw: &str) -> bool {
    classify(raw).is_ok()
}

/// What Foundation reads of a decimal (measured on macOS 27, tests/rmparity/fixtures/foundation_read):
/// the digits after the point stay at 128 or fewer, the exponent in -128..=254, the scale before
/// trailing zeros are dropped (exponent minus fraction digits) in -128..=127. A decimal keeps 38
/// digits, so each digit past that moves its scale up by one, and both the mantissa's own scale and
/// the final one must stay in range. Slightly narrower than Foundation where that is cheaper to say
/// (39-digit mantissas that fit 128 bits, more than 128 fraction digits behind a long mantissa,
/// exponents of -129 and below): those are refused, never guessed.
fn decimal_readable(int_part: &str, frac: &str, exp: i32) -> bool {
    let digits = int_part.chars().chain(frac.chars()).skip_while(|c| *c == '0').count();
    let frac = frac.len() as i64;
    let scale = i64::from(exp) - frac;
    let overflow = digits.saturating_sub(38) as i64;
    frac <= 128
        && (-128..=254).contains(&exp)
        && (-128..=127).contains(&scale)
        && (-128..=127).contains(&(scale + overflow))
        && overflow - frac <= 127
}

/// A number as `JSONSerialization` writes it.
pub fn number_serialization(n: &Number) -> Result<String, Unsupported> {
    match classify(&n.raw)? {
        Class::Integer(text) => Ok(text),
        Class::Double(f) => Ok(double_text(f, true)),
        Class::Decimal { negative, int_part, frac, exp } => decimal(negative, int_part, frac, exp),
    }
}

/// A decimal prints its digits back with the exponent applied. It keeps 38-39
/// digits and range limits that were not measured past 30 digits and a power of ten of 100.
fn decimal(negative: bool, int_part: &str, frac: &str, exp: i32) -> Result<String, Unsupported> {
    let all = format!("{int_part}{frac}");
    let digits = all.trim_start_matches('0');
    let kept = digits.trim_end_matches('0');
    if kept.is_empty() {
        return zero_decimal(exp, frac);
    }
    // i64 cannot overflow here: exp is an i32 and the lengths are bounded by the input size.
    let scale = i64::from(exp) - frac.len() as i64 + (digits.len() - kept.len()) as i64;
    if kept.len() > 30 || !scale_measured(scale) {
        return Err(Unsupported("decimal too wide to have been measured"));
    }
    let sign = if negative { "-" } else { "" };
    Ok(if scale >= 0 {
        format!("{sign}{kept}{}", "0".repeat(scale as usize))
    } else {
        let k = (-scale) as usize;
        if kept.len() > k {
            format!("{sign}{}.{}", &kept[..kept.len() - k], &kept[kept.len() - k..])
        } else {
            format!("{sign}0.{}{kept}", "0".repeat(k - kept.len()))
        }
    })
}

/// Foundation reads a decimal whose power of ten (exponent minus fraction digits) is in -128..=127
/// (measured); only +-100 was measured for the digits it prints, so only that much is written.
fn scale_measured(scale: i64) -> bool {
    scale.abs() <= 100
}

/// An all-zero decimal, signed or not, is 0 (measured: Foundation writes it so, `JSONEncoder` reads
/// it back as the double 0), within the same scale limit as any other decimal.
fn zero_decimal(exp: i32, frac: &str) -> Result<String, Unsupported> {
    if scale_measured(i64::from(exp) - frac.len() as i64) {
        Ok("0".to_string())
    } else {
        Err(Unsupported("decimal too wide to have been measured"))
    }
}

// Mutation: print every double with Rust's default `Display`.
#[cfg(feature = "mutant-display")]
fn double_text(f: f64, _serialization: bool) -> String {
    format!("{f}")
}

#[cfg(not(feature = "mutant-display"))]
fn double_text(f: f64, serialization: bool) -> String {
    if serialization { general_17(f) } else { swift_description(f) }
}

/// C `%.17g`.
fn general_17(f: f64) -> String {
    if f == 0.0 {
        return if f.is_sign_negative() { "-0" } else { "0" }.to_string();
    }
    let sign = if f < 0.0 { "-" } else { "" };
    let (digits, x) = scientific(&format!("{:.16e}", f.abs()));
    let trimmed = digits.trim_end_matches('0');
    if !(-4..17).contains(&x) {
        return exponent_form(sign, trimmed, x);
    }
    if x >= 0 {
        let x = x as usize;
        let int = &digits[..=x];
        let frac = digits[x + 1..].trim_end_matches('0');
        format!("{sign}{int}{}{frac}", if frac.is_empty() { "" } else { "." })
    } else {
        format!("{sign}0.{}{trimmed}", "0".repeat((-x - 1) as usize))
    }
}

/// A number as `JSONEncoder` writes it: an integer stays one, a double is printed the way Swift
/// prints one (without a trailing `.0`). A decimal is refused: the app never encodes one, and
/// Foundation's decimal to double conversion is not correctly rounded (measured), so there is
/// nothing to match.
fn number_encoder(n: &Number) -> Result<String, Unsupported> {
    match classify(&n.raw)? {
        Class::Integer(text) => Ok(text),
        Class::Double(f) => Ok(double_text(f, false)),
        Class::Decimal { int_part, frac, exp, .. } if int_part.chars().chain(frac.chars()).all(|c| c == '0') => zero_decimal(exp, frac),
        Class::Decimal { .. } => Err(Unsupported("decimal number in a JSONEncoder document")),
    }
}

/// Swift's `Double.description` minus a trailing `.0`: shortest digits that read back, plain
/// notation from 1e-4 up to 2^53, exponent form (`1e+16`, `1e-05`) outside.
fn swift_description(f: f64) -> String {
    if f == 0.0 {
        return if f.is_sign_negative() { "-0" } else { "0" }.to_string();
    }
    let sign = if f < 0.0 { "-" } else { "" };
    let (digits, x) = scientific(&format!("{:e}", f.abs()));
    if f.abs() >= 1e-4 && f.abs() <= 9007199254740992.0 {
        return if x >= 0 {
            let x = x as usize;
            if digits.len() <= x + 1 {
                format!("{sign}{digits}{}", "0".repeat(x + 1 - digits.len()))
            } else {
                format!("{sign}{}.{}", &digits[..=x], &digits[x + 1..])
            }
        } else {
            format!("{sign}0.{}{digits}", "0".repeat((-x - 1) as usize))
        };
    }
    exponent_form(sign, &digits, x)
}

/// The digits (point removed) and the decimal exponent of Rust's `{:e}` text.
fn scientific(e: &str) -> (String, i32) {
    let (mantissa, exp) = e.split_once('e').expect("exponent form");
    (mantissa.chars().filter(|c| *c != '.').collect(), exp.parse().expect("exponent"))
}

/// Exponent notation as C and Swift print it: `d[.ddd]e±XX`, at least two exponent digits.
fn exponent_form(sign: &str, digits: &str, x: i32) -> String {
    let frac = if digits.len() > 1 { format!(".{}", &digits[1..]) } else { String::new() };
    format!("{sign}{}{frac}e{}{:02}", &digits[..1], if x < 0 { '-' } else { '+' }, x.abs())
}

#[cfg(test)]
mod tests;
