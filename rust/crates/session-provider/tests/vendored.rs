//! The vendored herdr files are exactly the pinned upstream bytes and all of them load.
//! Expected values are literals copied from the upstream tag, not computed by the loader.

use std::{collections::BTreeSet, fs, path::PathBuf};

use session_provider::manifest::{Manifest, BUNDLED};
use sha2::{Digest, Sha256};

/// (canonical id, file, sha256 of the upstream blob at commit 2ecf19a9)
const UPSTREAM: [(&str, &str, &str); 22] = [
    (
        "amp",
        "amp.toml",
        "b5806b0dd21e2f5e752d0eac7f084d5ce2e3f275638cfd1234c42cc88152dc8c",
    ),
    (
        "agy",
        "antigravity.toml",
        "c25fc6bae935b7582d707120915287b52d39bf81b5ab3f368cd688739c6e0325",
    ),
    (
        "claude",
        "claude.toml",
        "e8b816a70edc1b5f91479acc9977f1f132a55b0c93845682611e91bdf8aa1920",
    ),
    (
        "cline",
        "cline.toml",
        "75fe33ec735c59638da8d62e16bddd257d9959e692edb83b1f11b7f28057866a",
    ),
    (
        "codex",
        "codex.toml",
        "d25cfddb5434259303fb0ac27b5b0e6d0558408e6901ee112bcd53de02bcda13",
    ),
    (
        "cursor",
        "cursor.toml",
        "753b1f7f632d42fa21139c2767ecbb5e1078748aba2e59407ac4932d3ce36ad7",
    ),
    (
        "devin",
        "devin.toml",
        "250c9cea1d60bdb965dc6056f3066b785e941d60242756fbaca73b57ca6b0f85",
    ),
    (
        "droid",
        "droid.toml",
        "d37e7c464177c0e8f3edce8d4fabc4bcc7a1874edf2c4c87a2f927888cf69ce9",
    ),
    (
        "gemini",
        "gemini.toml",
        "d7013b5e772852ecc595febf964f00b4f9edcbc6047a2a5421613a154d92520d",
    ),
    (
        "copilot",
        "github-copilot.toml",
        "b70c652584326a1a98475a5fcef16207dee9f23b65f8e78300f4fc2bb578cb11",
    ),
    (
        "grok",
        "grok.toml",
        "8db7a8de4cd782fce26600859d78db7167399feb4c76f303104bc1bb83ab602b",
    ),
    (
        "hermes",
        "hermes.toml",
        "533d21b65dea3a0c60c25d0475c9c900d28a5712b6392669a7788f75de2b6e85",
    ),
    (
        "kilo",
        "kilo.toml",
        "70f0ba4e58bc141fe69d7024013f973cd16e8616393079318914d70afeefef3b",
    ),
    (
        "kimi",
        "kimi.toml",
        "ede08c0d2d5024f7606dc0a1b2f7a9c6a0ebb99f3b6c58ca6757049856d06e05",
    ),
    (
        "kiro",
        "kiro.toml",
        "c8990f3c9d4810995be97e8df29836411e37d90f6ac9d9303f505787b504806b",
    ),
    (
        "letta",
        "letta.toml",
        "205b8c135584c86f9f529aa2d061109b5129085cc5c3124c6dbfe0e78fcdba43",
    ),
    (
        "maki",
        "maki.toml",
        "3b392170ee3082051266509f575a4640bde8d693b2f37ecf52157a641bc75b28",
    ),
    (
        "muse",
        "muse.toml",
        "b69c4d87fa9c19e3e6453b706fbe39c98a8b33ffbaa48e8cd5ae6751e9615074",
    ),
    (
        "opencode",
        "opencode.toml",
        "faa82aed2d76ad856528caae04232894594b74cc903aed3e522b3e725c5f2c95",
    ),
    (
        "pi",
        "pi.toml",
        "949f5f3bcfeb6db1261432697dd94a9ed625a733d70c00e6fc0910372fad7c66",
    ),
    (
        "qodercli",
        "qodercli.toml",
        "2089f70fc78c6576fd7128a00f4e7eedb85be81bde9ed73301b3b88000048961",
    ),
    (
        "qwen",
        "qwen.toml",
        "b27aa456af228e8a4ceac74f0dd431c33b21473b69314fc672a7fba474e2a7fe",
    ),
];
const LICENSE_SHA256: &str = "c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4";
const UPSTREAM_LINES: usize = 1798;

fn dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("manifests/herdr-v0.9.5")
}

fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

#[test]
fn vendored_manifest_set_matches_upstream() {
    let want: BTreeSet<&str> = UPSTREAM.iter().map(|u| u.1).collect();
    assert_eq!(want.len(), 22);

    // Disk, embedded registry and the UPSTREAM.md checksum block all name the same 22 files.
    let on_disk: BTreeSet<String> = fs::read_dir(dir())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n.ends_with(".toml"))
        .collect();
    assert_eq!(
        on_disk.iter().map(String::as_str).collect::<BTreeSet<_>>(),
        want
    );
    assert_eq!(
        BUNDLED.iter().map(|b| b.file).collect::<BTreeSet<_>>(),
        want
    );
    let notes = fs::read_to_string(dir().join("UPSTREAM.md")).unwrap();
    let listed: Vec<(&str, &str)> = notes
        .lines()
        .filter_map(|l| l.split_once("  "))
        .filter(|(h, _)| h.len() == 64 && h.bytes().all(|b| b.is_ascii_hexdigit()))
        .collect();
    assert_eq!(listed.len(), 23, "22 manifests and LICENSE");
    assert_eq!(
        listed.iter().map(|l| l.1).collect::<BTreeSet<_>>(),
        want.iter()
            .copied()
            .chain(["LICENSE"])
            .collect::<BTreeSet<_>>()
    );

    let mut lines = 0;
    for (id, file, sha) in UPSTREAM {
        let bytes = fs::read(dir().join(file)).unwrap();
        assert_eq!(sha256(&bytes), sha, "{file} differs from the upstream blob");
        assert!(
            listed.contains(&(sha, file)),
            "{file} digest missing from UPSTREAM.md"
        );
        let bundled = BUNDLED.iter().find(|b| b.file == file).unwrap();
        assert_eq!(bundled.id, id, "{file} canonical id");
        assert_eq!(
            bundled.toml.as_bytes(),
            bytes,
            "{file} embedded text differs from disk"
        );
        let m = Manifest::parse(bundled.toml).unwrap_or_else(|e| panic!("{file}: {e}"));
        assert_eq!(m.id(), id, "{file} manifest id");
        assert!(m.rule_ids().count() >= 1, "{file} has no rules");
        lines += bundled.toml.lines().count();
    }
    assert_eq!(lines, UPSTREAM_LINES);

    let license = fs::read(dir().join("LICENSE")).unwrap();
    assert_eq!(sha256(&license), LICENSE_SHA256);
    assert!(listed.contains(&(LICENSE_SHA256, "LICENSE")));
}

fn rule(body: &str) -> String {
    format!(
        "id = \"x\"\nversion = \"2026.01.01.1\"\nmin_engine_version = 1\n\n[[rules]]\nid = \"r\"\nstate = \"working\"\n{body}\n"
    )
}

#[test]
fn malformed_manifest_is_rejected() {
    assert!(Manifest::parse(&rule(r#"contains = ["a"]"#)).is_ok());
    // A `not` inside a `not` is legal: that is how a rule requires a marker.
    assert!(Manifest::parse(&rule(
        "contains = [\"a\"]\nnot = [{ not = [{ contains = [\"b\"] }] }]"
    ))
    .is_ok());

    let deep = (0..10).fold(r#"{ contains = ["a"] }"#.to_string(), |g, _| {
        format!("{{ all = [{g}] }}")
    });
    let cases: Vec<(&str, String, &str)> = vec![
        ("unknown rule field", rule("bogus = 1\ncontains = [\"a\"]"), "unknown field"),
        (
            "unknown manifest field",
            rule("contains = [\"a\"]").replace("min_engine_version = 1", "bogus = 1"),
            "unknown field",
        ),
        ("invalid region", rule("region = \"nowhere\"\ncontains = [\"a\"]"), "invalid region"),
        ("invalid regex", rule("regex = [\"(\"]"), "invalid regex pattern"),
        ("invalid line_regex", rule("line_regex = [\"[\"]"), "invalid line_regex pattern"),
        ("empty not gate", rule("contains = [\"a\"]\nnot = [{}]"), "empty not gate"),
        (
            "no positive matcher",
            rule("not = [{ contains = [\"a\"] }]"),
            "positive matcher",
        ),
        (
            "skip without state unknown",
            rule("skip_state_update = true\ncontains = [\"a\"]"),
            "skip_state_update requires",
        ),
        (
            "skip with visible evidence",
            rule("state = \"unknown\"\nskip_state_update = true\nvisible_working = true\ncontains = [\"a\"]")
                .replace("state = \"working\"\n", ""),
            "visible state evidence",
        ),
        (
            "engine above the implemented one",
            rule("contains = [\"a\"]").replace("min_engine_version = 1", "min_engine_version = 4"),
            "requires engine",
        ),
        (
            "top region below engine 3",
            rule("region = \"top_non_empty_lines(2)\"\ncontains = [\"a\"]"),
            "min_engine_version",
        ),
        (
            "missing version",
            rule("contains = [\"a\"]").replace("version = \"2026.01.01.1\"\n", ""),
            "version",
        ),
        (
            "non numeric version",
            rule("contains = [\"a\"]").replace("2026.01.01.1", "2026.x"),
            "dotted numeric",
        ),
        ("empty rule id", rule("contains = [\"a\"]").replace("id = \"r\"", "id = \" \""), "id must not be empty"),
        ("no rules", "id = \"x\"\nversion = \"1\"\n".to_string(), "at least one rule"),
        ("gate too deep", rule(&format!("all = [{deep}]")), "max depth"),
        (
            "matcher too long",
            rule(&format!("contains = [\"{}\"]", "a".repeat(513))),
            "max length",
        ),
    ];
    for (name, toml, needle) in cases {
        let err = Manifest::parse(&toml).expect_err(name);
        assert!(err.contains(needle), "{name}: {err:?} lacks {needle:?}");
    }
    // Rule-level failures name the rule.
    let err = Manifest::parse(&rule("region = \"nowhere\"\ncontains = [\"a\"]")).unwrap_err();
    assert!(err.starts_with("rule r:"), "{err}");
}
