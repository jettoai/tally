//! Matcher semantics on synthetic manifests: nested gates, priority order, CJK and line shapes.

use session_provider::{manifest::Manifest, State};

fn manifest(rules: &str) -> Manifest {
    Manifest::parse(&format!(
        "id = \"synthetic\"\nversion = \"1\"\nmin_engine_version = 3\n{rules}"
    ))
    .unwrap_or_else(|e| panic!("{e}"))
}

fn state(m: &Manifest, screen: &str) -> (State, Option<String>) {
    let v = m.evaluate(screen, None, None);
    (v.state, v.rule_id)
}

#[test]
fn nested_all_any_not_excludes_history() {
    let m = manifest(
        r#"
[[rules]]
id = "g"
state = "working"
all = [
  { contains = ["開始"] },
  { any = [{ line_regex = ['^進度：\d+$'] }, { contains = ["READY"] }] },
]
# Excluded when both history words appear, and unless "目前" is present (not inside not).
not = [{ contains = ["歷史", "提示"] }, { not = [{ contains = ["目前"] }] }]
"#,
    );
    let hit = Some("g".to_string());
    assert_eq!(
        state(&m, "開始\n目前\n進度：42\n"),
        (State::Working, hit.clone())
    );
    assert_eq!(
        state(&m, "開始\n目前\nREADY\n"),
        (State::Working, hit.clone())
    );
    // Only one of the two excluded words: not excluded.
    assert_eq!(
        state(&m, "歷史\n開始\n目前\n進度：42\n"),
        (State::Working, hit)
    );
    // Neither any-branch matches (line_regex is anchored per line).
    assert_eq!(state(&m, "開始\n目前\n進度：4x\n").0, State::Unknown);
    assert_eq!(state(&m, "開始\n目前\n 進度：42 \n").0, State::Unknown);
    // Both excluded words together.
    assert_eq!(
        state(&m, "開始\n目前\n進度：42\n歷史 與 提示\n").0,
        State::Unknown
    );
    // The double not requires "目前".
    assert_eq!(state(&m, "開始\n進度：42\n"), (State::Unknown, None));
    // A missing outer-all member.
    assert_eq!(state(&m, "目前\n進度：42\n").0, State::Unknown);
}

#[test]
fn priority_wins_and_ties_keep_file_order() {
    let rules = |first: &str, second: &str| {
        format!(
            r#"
[[rules]]
id = "{first}"
state = "working"
priority = 10
contains = ["m"]

[[rules]]
id = "{second}"
state = "blocked"
priority = 10
contains = ["m"]

[[rules]]
id = "top"
state = "idle"
priority = 20
contains = ["m", "x"]
"#
        )
    };
    let m = manifest(&rules("a", "b"));
    assert_eq!(m.rule_ids().collect::<Vec<_>>(), ["top", "a", "b"]);
    // The higher priority wins even though it is last in the file.
    assert_eq!(state(&m, "m x"), (State::Idle, Some("top".into())));
    // Without its own marker, the tie goes to the earlier rule in the file.
    assert_eq!(state(&m, "m"), (State::Working, Some("a".into())));
    // File order, not rule id or state, decides the tie.
    let swapped = manifest(&rules("b", "a"));
    assert_eq!(state(&swapped, "m"), (State::Working, Some("b".into())));
}

#[test]
fn contains_is_unicode_case_insensitive_and_line_regexes_may_hit_different_lines() {
    let m = manifest(
        r#"
[[rules]]
id = "accent"
state = "working"
priority = 3
contains = ["ÉCOUTE"]

[[rules]]
id = "two_lines"
state = "blocked"
priority = 2
line_regex = ['^提示：', '^完成$']

[[rules]]
id = "across"
state = "idle"
priority = 1
regex = ['一\n二']
"#,
    );
    assert_eq!(state(&m, "xx écoute yy\n").1.as_deref(), Some("accent"));
    // Two line_regex patterns, each satisfied by a different line.
    assert_eq!(
        state(&m, "提示：你好\n其他\n完成\n").1.as_deref(),
        Some("two_lines")
    );
    assert_eq!(state(&m, "提示：你好\n其他\n").0, State::Unknown);
    // A multi-line regex sees the whole region; the same text as a line_regex never could.
    assert_eq!(state(&m, "一\n二\n").1.as_deref(), Some("across"));
    assert_eq!(state(&m, "一 二\n").0, State::Unknown);
}

#[test]
fn rules_read_only_their_own_region() {
    let m = manifest(
        r#"
[[rules]]
id = "footer"
state = "working"
region = "bottom_non_empty_lines(2)"
contains = ["下"]

[[rules]]
id = "head"
state = "blocked"
region = "top_non_empty_lines(1)"
contains = ["上"]
"#,
    );
    // CJK lines with empty rows between them: the last two non-empty lines are 中 and 下.
    assert_eq!(state(&m, "上\n\n中\n\n下\n").1.as_deref(), Some("footer"));
    // 下 sits above the last two non-empty lines, so the footer rule must not see it.
    assert_eq!(state(&m, "下\n\n中\n\n零\n"), (State::Unknown, None));
    assert_eq!(state(&m, "上\n中\n零\n").1.as_deref(), Some("head"));
    assert_eq!(state(&m, "中\n上\n零\n"), (State::Unknown, None));
}

#[test]
fn skip_and_stateless_rules_return_unknown_with_their_rule_id() {
    let m = manifest(
        r#"
[[rules]]
id = "skip"
state = "unknown"
skip_state_update = true
priority = 5
contains = ["menu"]

[[rules]]
id = "plain"
state = "working"
contains = ["menu"]

[[rules]]
id = "stateless"
priority = 9
contains = ["silent"]
"#,
    );
    assert_eq!(state(&m, "menu"), (State::Unknown, Some("skip".into())));
    assert_eq!(
        state(&m, "silent"),
        (State::Unknown, Some("stateless".into()))
    );
}
