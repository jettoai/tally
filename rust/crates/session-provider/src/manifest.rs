//! Loader and matcher for the vendored herdr v0.9.5 detection manifests (Apache-2.0, see
//! `manifests/herdr-v0.9.5/UPSTREAM.md`). Schema, limits and matching follow herdr's
//! `src/detect/manifest.rs` at the pinned commit; the only deliberate difference is that a
//! screen with no matching rule is `unknown`, never herdr's idle fallback.

use std::{cmp::Reverse, sync::OnceLock};

use regex::Regex;
use serde::Deserialize;

use crate::regions::{Region, ENGINE_VERSION};
use crate::{State, Verdict};

const MAX_RULES_PER_MANIFEST: usize = 128;
const MAX_GATE_DEPTH: usize = 8;
const MAX_TOTAL_GATES: usize = 512;
const MAX_MATCHERS_PER_GATE: usize = 32;
const MAX_TOTAL_MATCHERS: usize = 1024;
const MAX_MATCHER_CHARS: usize = 512;

/// One vendored file: herdr's canonical provider id, the original file name, the original text.
pub struct Bundled {
    pub id: &'static str,
    pub file: &'static str,
    pub toml: &'static str,
}

macro_rules! bundled {
    ($(($id:literal, $file:literal)),* $(,)?) => {
        pub const BUNDLED: &[Bundled] = &[$(Bundled {
            id: $id,
            file: $file,
            toml: include_str!(concat!("../manifests/herdr-v0.9.5/", $file)),
        }),*];
    };
}

// Same order and ids as herdr's `BUNDLED_MANIFESTS` (`agy` is antigravity.toml, `copilot` is
// github-copilot.toml).
bundled![
    ("amp", "amp.toml"),
    ("agy", "antigravity.toml"),
    ("claude", "claude.toml"),
    ("cline", "cline.toml"),
    ("codex", "codex.toml"),
    ("cursor", "cursor.toml"),
    ("devin", "devin.toml"),
    ("droid", "droid.toml"),
    ("gemini", "gemini.toml"),
    ("grok", "grok.toml"),
    ("hermes", "hermes.toml"),
    ("kilo", "kilo.toml"),
    ("kimi", "kimi.toml"),
    ("kiro", "kiro.toml"),
    ("letta", "letta.toml"),
    ("maki", "maki.toml"),
    ("muse", "muse.toml"),
    ("opencode", "opencode.toml"),
    ("pi", "pi.toml"),
    ("qodercli", "qodercli.toml"),
    ("qwen", "qwen.toml"),
    ("copilot", "github-copilot.toml"),
];

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct RawManifest {
    id: String,
    version: Option<String>,
    min_engine_version: Option<u32>,
    #[serde(rename = "updated_at")]
    _updated_at: Option<String>,
    #[serde(default, rename = "aliases")]
    _aliases: Vec<String>,
    #[serde(default)]
    rules: Vec<RawRule>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct RawRule {
    id: String,
    state: Option<RawState>,
    #[serde(default)]
    priority: i32,
    #[serde(default = "default_region")]
    region: String,
    #[serde(default)]
    visible_idle: bool,
    #[serde(default)]
    visible_blocker: bool,
    #[serde(default)]
    visible_working: bool,
    #[serde(default)]
    skip_state_update: bool,
    #[serde(default)]
    all: Vec<RawGate>,
    #[serde(default)]
    any: Vec<RawGate>,
    #[serde(default, rename = "not")]
    not_gate: Vec<RawGate>,
    #[serde(default)]
    contains: Vec<String>,
    #[serde(default)]
    regex: Vec<String>,
    #[serde(default)]
    line_regex: Vec<String>,
}

#[derive(Debug, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
struct RawGate {
    #[serde(default)]
    all: Vec<RawGate>,
    #[serde(default)]
    any: Vec<RawGate>,
    #[serde(default, rename = "not")]
    not_gate: Vec<RawGate>,
    #[serde(default)]
    contains: Vec<String>,
    #[serde(default)]
    regex: Vec<String>,
    #[serde(default)]
    line_regex: Vec<String>,
}

#[derive(Debug, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum RawState {
    Idle,
    Working,
    Blocked,
    Unknown,
}

fn default_region() -> String {
    "whole_recent".to_string()
}

#[derive(Debug)]
struct Gate {
    all: Vec<Gate>,
    any: Vec<Gate>,
    not_gate: Vec<Gate>,
    /// Lowercased at load; the region is lowercased once per rule at match time.
    contains: Vec<String>,
    regex: Vec<Regex>,
    line_regex: Vec<Regex>,
}

#[derive(Debug)]
struct Rule {
    id: String,
    /// `None` for a skip rule (validated to say `unknown`), a rule naming no state or `unknown`.
    state: Option<State>,
    priority: i32,
    region: Region,
    gate: Gate,
}

#[derive(Debug)]
pub struct Manifest {
    id: String,
    version: String,
    /// Highest priority first; equal priorities keep file order.
    rules: Vec<Rule>,
}

#[derive(Default)]
struct Complexity {
    gates: usize,
    matchers: usize,
}

impl Manifest {
    /// Parses and fully validates one manifest (schema, limits, regions, regex compilation).
    pub fn parse(content: &str) -> Result<Self, String> {
        let raw: RawManifest = toml::from_str(content).map_err(|e| e.to_string())?;
        let version = raw.version.ok_or("manifest must include version")?;
        validate_version(&version)?;
        if raw.min_engine_version.is_some_and(|v| v > ENGINE_VERSION) {
            return Err(format!(
                "manifest requires engine {}, this crate implements {ENGINE_VERSION}",
                raw.min_engine_version.unwrap_or_default()
            ));
        }
        if raw.rules.is_empty() {
            return Err("manifest must contain at least one rule".to_string());
        }
        if raw.rules.len() > MAX_RULES_PER_MANIFEST {
            return Err(format!(
                "manifest contains {} rules, max is {MAX_RULES_PER_MANIFEST}",
                raw.rules.len()
            ));
        }
        let mut cx = Complexity::default();
        let mut rules = Vec::with_capacity(raw.rules.len());
        for r in raw.rules {
            let id = r.id.clone();
            rules.push(
                compile_rule(r, raw.min_engine_version, &mut cx)
                    .map_err(|e| format!("rule {id}: {e}"))?,
            );
        }
        rules.sort_by_key(|r| Reverse(r.priority));
        Ok(Self {
            id: raw.id,
            version,
            rules,
        })
    }

    pub fn id(&self) -> &str {
        &self.id
    }

    pub fn version(&self) -> &str {
        &self.version
    }

    /// Rule ids in evaluation order (priority descending, file order within a priority).
    pub fn rule_ids(&self) -> impl Iterator<Item = &str> {
        self.rules.iter().map(|r| r.id.as_str())
    }

    /// First matching rule wins. A rule on an OSC field that was not obtained stops the walk:
    /// it might have won, so the answer is `unknown`, not a lower rule's state.
    pub fn evaluate(
        &self,
        screen: &str,
        osc_title: Option<&str>,
        osc_progress: Option<&str>,
    ) -> Verdict {
        for rule in &self.rules {
            let Some(text) = rule.region.select(screen, osc_title, osc_progress) else {
                return self.verdict(State::Unknown, None);
            };
            if rule.gate.matches(text, &text.to_lowercase()) {
                return self.verdict(rule.state.unwrap_or(State::Unknown), Some(&rule.id));
            }
        }
        self.verdict(State::Unknown, None)
    }

    pub(crate) fn verdict(&self, state: State, rule_id: Option<&str>) -> Verdict {
        Verdict {
            state,
            rule_id: rule_id.map(str::to_string),
            manifest_version: Some(self.version.clone()),
        }
    }
}

impl Gate {
    fn matches(&self, text: &str, lower: &str) -> bool {
        self.contains.iter().all(|n| lower.contains(n.as_str()))
            && self.regex.iter().all(|r| r.is_match(text))
            && self
                .line_regex
                .iter()
                .all(|r| text.lines().any(|l| r.is_match(l)))
            && self.all.iter().all(|g| g.matches(text, lower))
            && (self.any.is_empty() || self.any.iter().any(|g| g.matches(text, lower)))
            && !self.not_gate.iter().any(|g| g.matches(text, lower))
    }
}

fn validate_version(v: &str) -> Result<(), String> {
    let ok = !v.is_empty()
        && v.split('.').all(|s| {
            !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<u64>().is_ok()
        });
    if ok {
        Ok(())
    } else {
        Err(format!("version {v:?} must be dotted numeric"))
    }
}

fn compile_rule(
    r: RawRule,
    min_engine_version: Option<u32>,
    cx: &mut Complexity,
) -> Result<Rule, String> {
    if r.id.trim().is_empty() {
        return Err("rule id must not be empty".to_string());
    }
    if r.skip_state_update {
        if r.state != Some(RawState::Unknown) {
            return Err("skip_state_update requires state = \"unknown\"".to_string());
        }
        if r.visible_idle || r.visible_blocker || r.visible_working {
            return Err("skip_state_update cannot carry visible state evidence".to_string());
        }
    }
    let region = Region::parse(&r.region).map_err(|name| format!("invalid region {name:?}"))?;
    if min_engine_version.is_some_and(|v| v < region.min_engine_version()) {
        return Err(format!(
            "region {:?} needs min_engine_version >= {}",
            r.region,
            region.min_engine_version()
        ));
    }
    let gate = RawGate {
        all: r.all,
        any: r.any,
        not_gate: r.not_gate,
        contains: r.contains,
        regex: r.regex,
        line_regex: r.line_regex,
    };
    Ok(Rule {
        state: match r.state {
            Some(RawState::Idle) => Some(State::Idle),
            Some(RawState::Working) => Some(State::Working),
            Some(RawState::Blocked) => Some(State::Blocked),
            Some(RawState::Unknown) | None => None,
        },
        id: r.id,
        priority: r.priority,
        region,
        gate: compile_gate(&gate, 0, false, cx)?,
    })
}

fn compile_gate(
    g: &RawGate,
    depth: usize,
    in_not: bool,
    cx: &mut Complexity,
) -> Result<Gate, String> {
    if depth > MAX_GATE_DEPTH {
        return Err(format!("gate exceeds max depth {MAX_GATE_DEPTH}"));
    }
    cx.gates += 1;
    if cx.gates > MAX_TOTAL_GATES {
        return Err(format!("manifest exceeds max gate count {MAX_TOTAL_GATES}"));
    }
    let direct = g.contains.len() + g.regex.len() + g.line_regex.len();
    if direct > MAX_MATCHERS_PER_GATE {
        return Err(format!(
            "gate has {direct} direct matchers, max is {MAX_MATCHERS_PER_GATE}"
        ));
    }
    cx.matchers += direct;
    if cx.matchers > MAX_TOTAL_MATCHERS {
        return Err(format!(
            "manifest exceeds max matcher count {MAX_TOTAL_MATCHERS}"
        ));
    }
    if g.contains
        .iter()
        .chain(&g.regex)
        .chain(&g.line_regex)
        .any(|m| m.chars().count() > MAX_MATCHER_CHARS)
    {
        return Err(format!("matcher exceeds max length {MAX_MATCHER_CHARS}"));
    }
    let positive = direct > 0 || !g.all.is_empty() || !g.any.is_empty();
    if in_not {
        if !positive && g.not_gate.is_empty() {
            return Err("empty not gate".to_string());
        }
    } else if !positive {
        return Err("gate must contain a positive matcher".to_string());
    }
    let nested = |gates: &[RawGate], in_not: bool, cx: &mut Complexity| {
        gates
            .iter()
            .map(|n| compile_gate(n, depth + 1, in_not, cx))
            .collect::<Result<Vec<_>, _>>()
    };
    let compile_regex = |patterns: &[String], field: &str| {
        patterns
            .iter()
            .map(|p| Regex::new(p).map_err(|e| format!("invalid {field} pattern {p:?}: {e}")))
            .collect::<Result<Vec<_>, _>>()
    };
    Ok(Gate {
        contains: g.contains.iter().map(|n| n.to_lowercase()).collect(),
        regex: compile_regex(&g.regex, "regex")?,
        line_regex: compile_regex(&g.line_regex, "line_regex")?,
        all: nested(&g.all, false, cx)?,
        any: nested(&g.any, false, cx)?,
        not_gate: nested(&g.not_gate, true, cx)?,
    })
}

/// The parsed bundled manifest for a canonical herdr id, including `claude` and `codex` (kept
/// loadable so their rules stay verified; `detect` never consults those two).
pub fn bundled(id: &str) -> Option<&'static Manifest> {
    static LOADED: OnceLock<Vec<(&'static str, Option<Manifest>)>> = OnceLock::new();
    LOADED
        .get_or_init(|| {
            BUNDLED
                .iter()
                .map(|b| (b.id, Manifest::parse(b.toml).ok()))
                .collect()
        })
        .iter()
        .find(|(bid, _)| *bid == id)
        .and_then(|(_, m)| m.as_ref())
}
