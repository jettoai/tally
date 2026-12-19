//! Properties of the layout writer that do not need the Swift oracle (the byte parity against
//! Swift is tests/run-rmparity-tests.sh).
use tally_integrations::json::{layout::render, scan::parse, value::{values_match, Json}};

fn json(text: &str) -> Json {
    parse(text.as_bytes()).expect("fixture parses").value
}

const ORIGINAL: &str = "{\n\t\"url\": \"a\\/b\",\n\t\"zeta\": {\"k\" : [1,\t2]},\n\t\"gone\": 0,\n\t\"alpha\": 1.50\n}\n";

#[test]
fn untouched_members_keep_their_original_bytes() {
    let target = json(r#"{"url":"a/b","zeta":{"k":[1,2]},"alpha":1.5,"new":true}"#);
    let out = String::from_utf8(render(&target, Some(ORIGINAL.as_bytes())).unwrap()).unwrap();
    for kept in ["\"a\\/b\"", "{\"k\" : [1,\t2]}", "1.50", "\"zeta\"", "\"url\""] {
        assert!(out.contains(kept), "{kept} lost in {out}");
    }
    assert!(!out.contains("gone"));
    // Original key order, then the added key, one tab per level.
    assert!(out.find("url").unwrap() < out.find("zeta").unwrap());
    assert!(out.ends_with("\t\"alpha\": 1.50,\n\t\"new\": true\n}\n"), "{out}");
}

#[test]
fn an_unchanged_value_returns_the_original_bytes() {
    let target = json(r#"{"alpha":1.5,"zeta":{"k":[1,2]},"gone":0,"url":"a/b"}"#);
    assert_eq!(render(&target, Some(ORIGINAL.as_bytes())).unwrap(), ORIGINAL.as_bytes());
}

#[test]
fn output_reads_back_as_the_target() {
    let target = json(r#"{"a":[{"x":1},{"x":2,"y":[]}],"b":{"c":null,"d":"\u0001"},"e":false}"#);
    for original in [None, Some(&b""[..]), Some(ORIGINAL.as_bytes())] {
        let out = render(&target, original).unwrap();
        assert!(values_match(&parse(&out).unwrap().value, &target));
    }
}

#[test]
fn duplicate_keys_fall_back_to_a_fresh_rendering() {
    let target = json(r#"{"a":2}"#);
    let out = render(&target, Some(b"{\n    \"a\": 1,\n    \"a\": 2\n}\n")).unwrap();
    assert_eq!(out, b"{\n  \"a\": 2\n}\n");
}

#[test]
fn a_fresh_float_is_written_the_way_foundation_writes_it() {
    let out = render(&json(r#"{"a":0.1}"#), None).unwrap();
    assert_eq!(out, b"{\n  \"a\": 0.10000000000000001\n}\n");
}
