//! The slice of Swift `String` semantics the dialog reader uses, over Characters. With the
//! `mutant-char` feature a unit is a `char` and `eq` is bytes, to show the parity run can tell.

#[cfg(not(feature = "mutant-char"))]
use tally_core::tokenstats::swift_str;
#[cfg(not(feature = "mutant-char"))]
use unicode_segmentation::UnicodeSegmentation;

/// ASCII whitespace as Unicode White_Space has it (what `Character.isWhitespace` says of an ASCII byte).
#[inline]
pub fn ws_byte(b: u8) -> bool {
    matches!(b, 9..=13 | 32)
}

/// The Characters of `s`. Two ASCII bytes are always two Characters (but for `\r\n`): only an extending,
/// joining or prepending scalar glues, and none is ASCII. So the string is cut there and the library
/// segments only the pieces that hold a non-ASCII scalar, which is a few per screen.
#[cfg(not(feature = "mutant-char"))]
pub fn units(s: &str) -> impl Iterator<Item = &str> {
    Units { rest: s, island: None }
}

/// Whether a Character boundary always falls between bytes `a` and `b`: two ASCII bytes break apart, but
/// for `\r\n`.
#[cfg(not(feature = "mutant-char"))]
fn apart(a: u8, b: u8) -> bool {
    a.is_ascii() && b.is_ascii() && !(a == b'\r' && b == b'\n')
}

#[cfg(not(feature = "mutant-char"))]
struct Units<'a> {
    rest: &'a str,
    island: Option<unicode_segmentation::Graphemes<'a>>,
}

#[cfg(not(feature = "mutant-char"))]
impl<'a> Iterator for Units<'a> {
    type Item = &'a str;

    fn next(&mut self) -> Option<&'a str> {
        loop {
            if let Some(g) = self.island.as_mut().and_then(Iterator::next) {
                return Some(g);
            }
            self.island = None;
            let b = self.rest.as_bytes();
            let first = *b.first()?;
            if b.len() == 1 || apart(first, b[1]) {
                let (head, tail) = self.rest.split_at(1);
                self.rest = tail;
                return Some(head);
            }
            let end = (1..b.len()).find(|&i| apart(b[i - 1], b[i])).unwrap_or(b.len());
            let (piece, tail) = self.rest.split_at(end);
            self.rest = tail;
            self.island = Some(piece.graphemes(true));
        }
    }
}

#[cfg(feature = "mutant-char")]
pub fn units(s: &str) -> impl Iterator<Item = &str> {
    s.char_indices().map(move |(i, c)| &s[i..i + c.len_utf8()])
}

/// `a == b` on Characters (canonical equivalence).
pub fn eq(a: &str, b: &str) -> bool {
    #[cfg(not(feature = "mutant-char"))]
    return swift_str::eq(a, b);
    #[cfg(feature = "mutant-char")]
    return a == b;
}

/// ASCII where every byte is its own Character; `"\r\n"` is the one ASCII cluster of two.
fn bytewise(s: &str) -> bool {
    s.is_ascii() && !s.contains('\r')
}

/// `trimmingCharacters(in: .whitespaces)`: tab and the Unicode space separators, and U+200B, which
/// Foundation's set holds though Unicode does not call it a space (every scalar enumerated on macOS 27:
/// `9 20 a0 1680 2000-200b 202f 205f 3000`). swift_str::trim_whitespace leaves U+200B out.
pub fn trim(s: &str) -> &str {
    s.trim_matches(|c| matches!(c, '\t' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'..='\u{200b}' | '\u{202f}' | '\u{205f}' | '\u{3000}'))
}

/// `s.hasPrefix(p)`.
pub fn has_prefix(s: &str, p: &str) -> bool {
    if bytewise(s) && bytewise(p) {
        return s.as_bytes().starts_with(p.as_bytes());
    }
    let mut got = units(s);
    units(p).all(|want| got.next().is_some_and(|g| eq(g, want)))
}

/// `s.contains(p)`: the match starts and ends on Character boundaries.
pub fn contains(s: &str, p: &str) -> bool {
    if bytewise(s) && bytewise(p) {
        return s.contains(p);
    }
    if bytewise(p) {
        // An ASCII needle of ours (no K, `, ;) has no canonical twin, so a Character span equals it
        // only as the same bytes, and only if both ends fall on Character boundaries.
        return s.match_indices(p).any(|(i, _)| on_boundary(s, i) && on_boundary(s, i + p.len()));
    }
    let hay: Vec<&str> = units(s).collect();
    let want: Vec<&str> = units(p).collect();
    want.is_empty() || hay.windows(want.len()).any(|w| w.iter().zip(&want).all(|(g, p)| eq(g, p)))
}

#[cfg(not(feature = "mutant-char"))]
fn on_boundary(s: &str, at: usize) -> bool {
    if let (Some(&a), Some(&b)) = (s.as_bytes().get(at.wrapping_sub(1)), s.as_bytes().get(at)) {
        if apart(a, b) {
            return true;
        }
    }
    unicode_segmentation::GraphemeCursor::new(at, s.len(), true).is_boundary(s, 0).unwrap_or(false)
}

#[cfg(feature = "mutant-char")]
fn on_boundary(_: &str, _: usize) -> bool {
    true
}

/// `Character.isWhitespace`: decided by the first scalar.
pub fn is_ws_unit(g: &str) -> bool {
    g.chars().next().is_some_and(char::is_whitespace)
}

/// `Character.isASCII` (`"\r\n"` counts).
pub fn is_ascii_unit(g: &str) -> bool {
    g == "\r\n" || (g.len() == 1 && g.is_ascii())
}

/// `text.filter { !$0.isWhitespace }`.
pub fn packed(s: &str) -> String {
    if s.is_ascii() {
        return s.bytes().filter(|&b| !ws_byte(b)).map(char::from).collect();
    }
    units(s).filter(|g| !is_ws_unit(g)).collect()
}

/// `text.lowercased()`: the full mapping scalar by scalar. `str::to_lowercase` would write a final
/// sigma as `ς` by its neighbours, which Swift does not (the `mutant-sigma` build does exactly that).
pub fn lower(s: &str) -> String {
    if s.is_ascii() {
        return s.to_ascii_lowercase();
    }
    #[cfg(feature = "mutant-sigma")]
    return s.to_lowercase();
    #[cfg(not(feature = "mutant-sigma"))]
    return s.chars().flat_map(char::to_lowercase).collect();
}

/// `s.count`.
fn count(s: &str) -> usize {
    if bytewise(s) { s.len() } else { units(s).count() }
}

/// `modelMenuComposerBorder`: a line of `─` alone, ten or more.
pub fn is_border(line: &str) -> bool {
    let drawn = trim(line);
    drawn.starts_with('─') && count(drawn) >= 10 && units(drawn).all(|g| eq(g, "─"))
}

/// `holdsRow` for one line: the line is the choice `label`, `❯` and indentation taken off.
pub fn is_row(line: &str, label: &str) -> bool {
    let mut drawn = trim(line);
    if has_prefix(drawn, "❯") {
        let first = units(drawn).next().map_or(0, str::len);
        drawn = trim(&drawn[first..]);
    }
    eq(drawn, label)
}
