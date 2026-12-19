//! What a captured pane becomes before anyone reads it: physical rows, valid UTF-8, no control
//! sequences, a bounded size. Matching (`wait-text`) runs on the cleaned rows BEFORE the size bound,
//! so a long screen cannot hide a hit.

pub const MAX_BYTES: usize = 65_536;
pub const MAX_NEEDLE: usize = 256;

/// One physical row of `capture-pane -p` output: invalid UTF-8 becomes U+FFFD (decoded first, so a
/// continuation byte of a valid character is never taken for a C1 control), ESC and 8-bit C1
/// sequences are consumed with their parameters and terminator, and any other control is dropped.
/// A control string (OSC, DCS, SOS, PM, APC) left open at the end of the row drops its content.
pub fn clean_row(raw: &[u8]) -> String {
    let chars: Vec<char> = String::from_utf8_lossy(raw).chars().collect();
    let mut out = String::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        i += 1;
        match c {
            '\u{1b}' => match chars.get(i) {
                Some('[') => i = skip_csi(&chars, i + 1),
                Some(']' | 'P' | 'X' | '^' | '_') => i = skip_string(&chars, i + 1),
                Some(' '..='/') => {
                    while chars.get(i).is_some_and(|n| (' '..='/').contains(n)) {
                        i += 1;
                    }
                    i += 1; // the final byte
                }
                Some(_) => i += 1,
                None => {}
            },
            '\u{9b}' => i = skip_csi(&chars, i),
            '\u{90}' | '\u{98}' | '\u{9d}' | '\u{9e}' | '\u{9f}' => i = skip_string(&chars, i),
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

/// After `CSI`: parameter and intermediate bytes, then one final byte.
fn skip_csi(chars: &[char], mut i: usize) -> usize {
    while chars.get(i).is_some_and(|n| ('\u{20}'..='\u{3f}').contains(n)) {
        i += 1;
    }
    if chars.get(i).is_some_and(|n| ('\u{40}'..='\u{7e}').contains(n)) {
        i += 1;
    }
    i
}

/// After a control-string introducer: up to BEL, `ESC \` or ST. Open at the end: everything goes.
/// An ESC that is not followed by `\` ends the string and starts the next sequence.
fn skip_string(chars: &[char], mut i: usize) -> usize {
    while let Some(&c) = chars.get(i) {
        match c {
            '\u{7}' | '\u{9c}' => return i + 1,
            '\u{1b}' => return if chars.get(i + 1) == Some(&'\\') { i + 2 } else { i },
            _ => i += 1,
        }
    }
    i
}

/// The rows of one capture: each line of the output, the trailing newline not making another.
pub fn rows(raw: &[u8]) -> Vec<String> {
    if raw.is_empty() {
        return Vec::new();
    }
    raw.strip_suffix(b"\n").unwrap_or(raw).split(|b| *b == b'\n').map(clean_row).collect()
}

/// The text `wait-text` looks for: one non-empty line of at most 256 bytes without a control.
#[derive(Debug, PartialEq, Eq)]
pub struct Needle(String);

impl Needle {
    pub fn parse(text: &str) -> Result<Needle, &'static str> {
        if text.is_empty() {
            return Err("the text to wait for is empty");
        }
        if text.len() > MAX_NEEDLE {
            return Err("the text to wait for is longer than 256 bytes");
        }
        if text.chars().any(char::is_control) {
            return Err("the text to wait for holds a newline or another control character");
        }
        Ok(Needle(text.to_string()))
    }
}

/// The 1-based number of the first row holding the needle (case-sensitive, literal).
pub fn first_match(rows: &[String], needle: &Needle) -> Option<usize> {
    rows.iter().position(|r| r.contains(needle.0.as_str())).map(|i| i + 1)
}

#[derive(Debug, PartialEq, Eq)]
pub struct Fit {
    pub screen: Vec<String>,
    pub history: Vec<String>,
    pub truncated: bool,
}

/// At most `max_screen` rows of the screen and `max_history` of the history (the latest of each),
/// and at most [`MAX_BYTES`] of text in all, rows joined by one LF. The screen is served first, from
/// its bottom row up; one row wider than what is left is cut at a character boundary; the history
/// takes what remains, latest rows first.
pub fn fit(mut screen: Vec<String>, mut history: Vec<String>, max_screen: usize, max_history: usize) -> Fit {
    let mut truncated = false;
    let mut keep_last = |rows: &mut Vec<String>, n: usize| {
        if rows.len() > n {
            rows.drain(..rows.len() - n);
            truncated = true;
        }
    };
    keep_last(&mut screen, max_screen);
    keep_last(&mut history, max_history);
    let mut left = MAX_BYTES;
    let screen = take_bottom(screen, &mut left, &mut truncated, true);
    let history = take_bottom(history, &mut left, &mut truncated, false);
    Fit { screen, history, truncated }
}

/// The bottom rows that fit in `left` (each costs its bytes plus one LF), oldest first. `cut_one`
/// lets a single row that alone exceeds `left` be kept in part.
fn take_bottom(rows: Vec<String>, left: &mut usize, truncated: &mut bool, cut_one: bool) -> Vec<String> {
    let mut kept: Vec<String> = Vec::new();
    for row in rows.into_iter().rev() {
        let cost = row.len() + 1;
        if cost <= *left {
            *left -= cost;
            kept.push(row);
            continue;
        }
        *truncated = true;
        if cut_one && kept.is_empty() && *left > 1 {
            let mut end = *left - 1;
            while !row.is_char_boundary(end) {
                end -= 1;
            }
            *left = 0;
            kept.push(row[..end].to_string());
        }
        break;
    }
    kept.reverse();
    kept
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clean(s: &str) -> String {
        clean_row(s.as_bytes())
    }

    #[test]
    fn sgr_csi_osc_dcs_and_c1_forms_are_consumed_whole() {
        assert_eq!(clean("a\x1b[1;31mred\x1b[0m b"), "ared b");
        assert_eq!(clean("a\x1b]0;HIDDEN_OSC\x07b"), "ab");
        assert_eq!(clean("a\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\"), "alink");
        assert_eq!(clean("a\x1bPq#0;HIDDEN\x1b\\b"), "ab");
        assert_eq!(clean("a\u{9b}31mb"), "ab");
        assert_eq!(clean("a\u{9d}0;HIDDEN\u{9c}b"), "ab");
        assert_eq!(clean("a\x1b(Bb\x1b7\x1b=c"), "abc");
    }

    #[test]
    fn an_open_control_string_drops_its_content_and_nothing_else_survives_it() {
        assert_eq!(clean("keep\x1b]0;HIDDEN_OSC no terminator"), "keep");
        assert_eq!(clean("keep\x1b[31"), "keep");
        assert_eq!(clean("a\x1b"), "a");
    }

    #[test]
    fn leftover_controls_go_and_text_with_a_continuation_byte_of_c1_value_stays() {
        assert_eq!(clean("a\x00b\x07c\x7fd\u{85}e"), "abcde");
        // 盛 is E7 9B 9B: its trailing bytes are 0x9B, the 8-bit CSI, and must stay characters.
        assert_eq!(clean("盛x"), "盛x");
        assert_eq!(clean_row(b"ok \xff\xfe end"), "ok \u{fffd}\u{fffd} end");
        assert_eq!(clean_row(b"cut \xe7\x9b"), "cut \u{fffd}");
    }

    #[test]
    fn rows_keep_blank_lines_and_the_final_newline_makes_no_row() {
        assert_eq!(rows(b"a\n\nb\n\n"), ["a", "", "b", ""]);
        assert_eq!(rows(b"\n"), [""]);
        assert!(rows(b"").is_empty());
    }

    #[test]
    fn a_needle_is_one_non_empty_line_of_at_most_256_bytes() {
        assert!(Needle::parse("x").is_ok());
        assert!(Needle::parse(&"a".repeat(256)).is_ok());
        assert!(Needle::parse(&"a".repeat(257)).is_err());
        assert!(Needle::parse(&"畫".repeat(86)).is_err()); // 258 bytes
        assert!(Needle::parse("").is_err());
        assert!(Needle::parse("a\nb").is_err());
        assert!(Needle::parse("a\x1bb").is_err());
    }

    #[test]
    fn the_first_matching_row_is_numbered_from_one_and_case_matters() {
        let r: Vec<String> = ["a", "Case[1]", "case[1]"].map(String::from).to_vec();
        assert_eq!(first_match(&r, &Needle::parse("Case[1]").unwrap()), Some(2));
        assert_eq!(first_match(&r, &Needle::parse("ase[1]").unwrap()), Some(2));
        assert_eq!(first_match(&r, &Needle::parse("CASE").unwrap()), None);
    }

    #[test]
    fn the_screen_comes_first_the_history_takes_what_is_left_and_cuts_stay_on_characters() {
        let screen = vec!["畫".repeat(10_000), "標記-last".into()]; // 30,000 + 10 bytes
        let history: Vec<String> = (0..100).map(|i| format!("h{i:03}-{}", "x".repeat(996))).collect(); // 1,000 each
        let f = fit(screen.clone(), history, 200, 800);
        let total: usize = f.screen.iter().chain(&f.history).map(|r| r.len() + 1).sum();
        assert!(total <= MAX_BYTES, "{total}");
        assert!(f.truncated);
        assert_eq!(f.screen, screen);
        assert!(f.history.len() < 100 && f.history.last().unwrap().starts_with("h099"));

        let wide = vec!["畫".repeat(30_000), "標記".into()];
        let f = fit(wide, vec![], 200, 800);
        assert_eq!(f.screen, ["標記"]);
        let f = fit(vec!["畫".repeat(30_000)], vec![], 200, 800);
        assert!(f.truncated && f.screen[0].len() < MAX_BYTES && f.screen[0].chars().all(|c| c == '畫'));
    }

    #[test]
    fn rows_beyond_the_requested_counts_keep_the_latest_and_say_so() {
        let screen: Vec<String> = (0..5).map(|i| format!("s{i}")).collect();
        let f = fit(screen.clone(), vec!["h0".into(), "h1".into(), "h2".into()], 3, 2);
        assert_eq!((f.screen.as_slice(), f.history.as_slice(), f.truncated), (&screen[2..], &["h1".to_string(), "h2".to_string()][..], true));
        assert!(!fit(screen, vec![], 5, 0).truncated);
    }
}
