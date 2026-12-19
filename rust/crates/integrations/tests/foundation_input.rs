//! What the Foundation-mode reader (`json::scan::parse_foundation`) takes in: number texts and text
//! encodings. The oracle is real `JSONSerialization` on macOS 27: tests/rmparity/fixtures/
//! foundation_read/native.tsv holds one row per input (hex bytes) with Foundation's own verdict,
//! produced by tests/rmparity/foundation_read_probe.swift (tests/run-rmparity-tests.sh re-runs it).
//! Columns: name, input hex, Foundation reads it (OK/ERR), this reader should read it (OK/ERR), and
//! for rows Foundation reads but this reader refuses on purpose, the rule that refuses them.
use tally_integrations::json::scan::parse_foundation;

struct Row {
    name: String,
    bytes: Vec<u8>,
    native: bool,
    expected: bool,
    why: String,
}

fn rows() -> Vec<Row> {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../tests/rmparity/fixtures/foundation_read/native.tsv");
    std::fs::read_to_string(path)
        .unwrap()
        .lines()
        .map(|line| {
            let f: Vec<&str> = line.split('\t').collect();
            assert_eq!(f.len(), 5, "{line:.60}");
            let bytes = (0..f[1].len()).step_by(2).map(|i| u8::from_str_radix(&f[1][i..i + 2], 16).unwrap()).collect();
            Row { name: f[0].into(), bytes, native: f[2] == "OK", expected: f[3] == "OK", why: f[4].into() }
        })
        .collect()
}

#[test]
fn reads_nothing_foundation_refuses_and_refuses_only_what_is_named() {
    let rows = rows();
    let mut wrong = Vec::new();
    for r in &rows {
        let got = parse_foundation(&r.bytes).is_some();
        // The invariant: an input Foundation refuses must never be read (the file would be rewritten
        // while the app calls it unreadable). The pin: the exact accepted set, so it cannot shrink.
        if got && !r.native || got != r.expected || (r.native && !got && r.why.is_empty()) {
            wrong.push(format!("{} (Foundation {}, expected {}, got {})", r.name, r.native, r.expected, got));
        }
    }
    assert!(wrong.is_empty(), "{} of {} rows differ:\n{}", wrong.len(), rows.len(), wrong.join("\n"));
    // Every dimension of the matrix is present, and each side of each verdict.
    for prefix in ["enc-utf16le", "enc-utf16be", "enc-utf32be", "enc-utf32le", "num-zerofrac", "num-zero-frac", "num-bigint", "num-mix", "fz"] {
        assert!(rows.iter().any(|r| r.name.starts_with(prefix) && r.native) || prefix == "enc-utf32le", "{prefix}");
        assert!(rows.iter().any(|r| r.name.starts_with(prefix) && !r.native), "{prefix}");
    }
    for why in ["exponent", "fraction-digits", "scale", "mantissa-digits", "no-byte-order-mark"] {
        assert!(rows.iter().any(|r| r.why == why), "no row for the refusal {why}");
    }
}

// The two shapes of the original report, with the readings Foundation gave for them.
#[test]
fn p2_6036_cancelling_scales_are_refused() {
    let number = |text: &str| parse_foundation(format!("[{text}]").as_bytes()).is_some();
    let zeros = |n: usize| "0".repeat(n);
    assert!(!number(&format!("0.{}e129", zeros(129))));
    assert!(!number(&format!("0.{}1e129", zeros(128))));
    assert!(number(&format!("0.{}e128", zeros(128))));
    assert!(number(&format!("0.{}e254", zeros(128))));
    assert!(!number(&format!("0.{}e255", zeros(128))));
    assert!(number(&format!("0.{}e9999", zeros(17))));
    assert!(!number(&format!("0.{}e-9999", zeros(17))));
}

#[cfg(unix)]
mod settings {
    use std::path::PathBuf;
    use tally_integrations::ops::settings_hooks::{remove, ErrorKind, HookSpec};

    const HOOKS: &str = r#"{"model":"m","hooks":{"Notification":[{"hooks":[{"command":"/usr/local/bin/tally hook-notify claude"}]}]}}"#;

    fn file(name: &str, bytes: &[u8]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("tally-foundation-input-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("settings.json");
        std::fs::write(&file, bytes).unwrap();
        file
    }

    fn utf16(text: &str, mark: [u8; 2], unit: fn(u16) -> [u8; 2]) -> Vec<u8> {
        mark.into_iter().chain(text.encode_utf16().flat_map(unit)).collect()
    }

    // Foundation reads these files, so our hook must come out of them; the rest is written fresh,
    // as UTF-8 (the same as Swift, whose scanner cannot lay out bytes that are not UTF-8).
    #[test]
    fn a_hook_comes_out_of_a_utf16_or_utf32_settings_file() {
        let utf32: Vec<u8> = [0, 0, 0xFE, 0xFF].into_iter().chain(HOOKS.chars().flat_map(|c| (c as u32).to_be_bytes())).collect();
        for (name, bytes) in [
            ("le", utf16(HOOKS, [0xFF, 0xFE], u16::to_le_bytes)),
            ("be", utf16(HOOKS, [0xFE, 0xFF], u16::to_be_bytes)),
            ("utf32be", utf32),
        ] {
            let f = file(name, &bytes);
            assert_eq!(remove(&f, HookSpec::Notification), Ok(true), "{name}");
            assert_eq!(std::fs::read_to_string(&f).unwrap(), "{\n  \"model\": \"m\"\n}\n", "{name}");
        }
    }

    #[test]
    fn a_utf16_file_without_our_hook_keeps_its_bytes() {
        let bytes = utf16(r#"{"model":"m"}"#, [0xFF, 0xFE], u16::to_le_bytes);
        let f = file("untouched", &bytes);
        assert_eq!(remove(&f, HookSpec::Notification), Ok(false));
        assert_eq!(std::fs::read(&f).unwrap(), bytes);
    }

    // Foundation reads no UTF-32LE mark, and a file without a mark is not decoded here: both are
    // unreadable and left as they were, never rewritten.
    #[test]
    fn unmarked_or_unreadable_encodings_are_left_alone() {
        let utf32le: Vec<u8> = [0xFF, 0xFE, 0, 0].into_iter().chain(HOOKS.chars().flat_map(|c| (c as u32).to_le_bytes())).collect();
        let no_mark: Vec<u8> = HOOKS.encode_utf16().flat_map(u16::to_le_bytes).collect();
        let raw_nul = utf16(&HOOKS.replace("\"m\"", "\"\u{0}\""), [0xFF, 0xFE], u16::to_le_bytes);
        let (head, tail) = HOOKS.split_once("\"m\"").unwrap();
        let lone_surrogate: Vec<u8> = [0xFF, 0xFE]
            .into_iter()
            .chain(format!("{head}\"").encode_utf16().chain([0xD83D]).chain(format!("\"{tail}").encode_utf16()).flat_map(u16::to_le_bytes))
            .collect();
        let mut truncated = utf16(HOOKS, [0xFF, 0xFE], u16::to_le_bytes);
        truncated.pop();
        for (name, bytes) in [("utf32le", utf32le), ("nomark", no_mark), ("nul", raw_nul), ("surrogate", lone_surrogate), ("truncated", truncated)] {
            let f = file(name, &bytes);
            assert_eq!(remove(&f, HookSpec::Notification), Err(ErrorKind::Unreadable), "{name}");
            assert_eq!(std::fs::read(&f).unwrap(), bytes, "{name}");
        }
    }
}
