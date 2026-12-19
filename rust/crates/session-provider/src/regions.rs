//! Region selection over a verified screen sample, ported from herdr v0.9.5
//! (`src/detect/manifest.rs`, Apache-2.0). Samples are LF-only (`screen.rs` rejects CR), so the
//! `len + 1` line offsets below are exact.

/// Highest manifest engine version this crate implements (herdr v0.9.5 `MANIFEST_ENGINE_VERSION`).
pub const ENGINE_VERSION: u32 = 3;
const TOP_NON_EMPTY_LINES_ENGINE_VERSION: u32 = 3;
const MAX_TOP_REGION_LINE_COUNT: usize = u16::MAX as usize;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Region {
    WholeRecent,
    BottomLines(usize),
    BottomNonEmptyLines(usize),
    TopNonEmptyLines(usize),
    AfterLastPromptMarker,
    BeforeCurrentPromptMarker,
    WholeRecentWithoutCurrentPromptMarker,
    CurrentPromptBlockMarker,
    AfterCurrentPromptBlockMarker,
    PromptBoxBody,
    AbovePromptBox,
    LastNonEmptyAbovePromptBox,
    AfterLastHorizontalRule,
    OscTitle,
    OscProgress,
}

impl Region {
    /// Parses a manifest `region` value; the error is the offending name.
    pub fn parse(spec: &str) -> Result<Self, String> {
        let spec = spec.trim();
        Ok(match spec {
            "whole_recent" => Self::WholeRecent,
            "after_last_prompt_marker" => Self::AfterLastPromptMarker,
            "before_current_prompt_marker" => Self::BeforeCurrentPromptMarker,
            "whole_recent_without_current_prompt_marker" => {
                Self::WholeRecentWithoutCurrentPromptMarker
            }
            "current_prompt_block_marker" => Self::CurrentPromptBlockMarker,
            "after_current_prompt_block_marker" => Self::AfterCurrentPromptBlockMarker,
            "prompt_box_body" => Self::PromptBoxBody,
            "above_prompt_box" => Self::AbovePromptBox,
            "last_non_empty_above_prompt_box" => Self::LastNonEmptyAbovePromptBox,
            "after_last_horizontal_rule" => Self::AfterLastHorizontalRule,
            "osc_title" => Self::OscTitle,
            "osc_progress" => Self::OscProgress,
            _ => {
                if let Some(n) = count(spec, "bottom_lines") {
                    Self::BottomLines(n)
                } else if let Some(n) = count(spec, "bottom_non_empty_lines") {
                    Self::BottomNonEmptyLines(n)
                } else if let Some(n) = top_count(spec) {
                    Self::TopNonEmptyLines(n)
                } else {
                    return Err(spec.to_string());
                }
            }
        })
    }

    /// Lowest `min_engine_version` a manifest using this region may declare.
    pub fn min_engine_version(&self) -> u32 {
        match self {
            Self::TopNonEmptyLines(_) => TOP_NON_EMPTY_LINES_ENGINE_VERSION,
            _ => 1,
        }
    }

    /// The region's text, or `None` when it is an OSC region whose field was not obtained
    /// (`Some("")` is an observed empty value and stays distinct).
    pub fn select<'a>(
        &self,
        screen: &'a str,
        osc_title: Option<&'a str>,
        osc_progress: Option<&'a str>,
    ) -> Option<&'a str> {
        Some(match *self {
            Self::OscTitle => return osc_title,
            Self::OscProgress => return osc_progress,
            Self::WholeRecent => screen,
            Self::BottomLines(n) => bottom_lines(screen, n),
            Self::BottomNonEmptyLines(n) => bottom_non_empty_lines(screen, n),
            Self::TopNonEmptyLines(n) => top_non_empty_lines(screen, n),
            Self::AfterLastPromptMarker => after_last_prompt_marker(screen),
            Self::BeforeCurrentPromptMarker => before_current_prompt_marker(screen),
            Self::WholeRecentWithoutCurrentPromptMarker => {
                if current_prompt_index(&screen.lines().collect::<Vec<_>>()).is_some() {
                    ""
                } else {
                    screen
                }
            }
            Self::CurrentPromptBlockMarker => current_prompt_block_marker(screen).unwrap_or(""),
            Self::AfterCurrentPromptBlockMarker => {
                after_current_prompt_block_marker(screen).unwrap_or("")
            }
            Self::PromptBoxBody => prompt_box_body(screen).unwrap_or(""),
            Self::AbovePromptBox => above_prompt_box(screen),
            Self::LastNonEmptyAbovePromptBox => last_non_empty_line(above_prompt_box(screen)),
            Self::AfterLastHorizontalRule => after_last_horizontal_rule(screen),
        })
    }
}

fn count(spec: &str, name: &str) -> Option<usize> {
    spec.strip_prefix(name)?
        .strip_prefix('(')?
        .strip_suffix(')')?
        .parse::<usize>()
        .ok()
}

fn top_count(spec: &str) -> Option<usize> {
    let n = spec
        .strip_prefix("top_non_empty_lines")?
        .strip_prefix('(')?
        .strip_suffix(')')?;
    if n.starts_with('0') || !n.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    n.parse::<usize>()
        .ok()
        .filter(|n| *n <= MAX_TOP_REGION_LINE_COUNT)
}

fn bottom_lines(content: &str, n: usize) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    slice_from_line(content, &lines, lines.len().saturating_sub(n))
}

fn bottom_non_empty_lines(content: &str, n: usize) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    let start = lines
        .iter()
        .enumerate()
        .rev()
        .filter(|(_, l)| !l.trim().is_empty())
        .take(n)
        .last()
        .map(|(i, _)| i);
    match start {
        Some(i) => slice_from_line(content, &lines, i),
        None => "",
    }
}

fn top_non_empty_lines(content: &str, n: usize) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    let end = lines
        .iter()
        .enumerate()
        .filter(|(_, l)| !l.trim().is_empty())
        .take(n)
        .last()
        .map(|(i, _)| i);
    match end {
        Some(i) => &content[..line_start(content, &lines, i + 1)],
        None => "",
    }
}

fn after_last_prompt_marker(content: &str) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    match lines.iter().rposition(|l| prompt_line(l)) {
        Some(i) => slice_from_line(content, &lines, i + 1),
        None => content,
    }
}

fn before_current_prompt_marker(content: &str) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    match current_prompt_index(&lines) {
        Some(i) => &content[..line_start(content, &lines, i)],
        None => content,
    }
}

fn current_prompt_block_marker(content: &str) -> Option<&str> {
    let lines: Vec<&str> = content.lines().collect();
    let prompt = current_prompt_index(&lines)?;
    lines[..prompt]
        .iter()
        .rev()
        .find(|l| block_marker_line(l))
        .copied()
}

fn after_current_prompt_block_marker(content: &str) -> Option<&str> {
    let lines: Vec<&str> = content.lines().collect();
    let prompt = current_prompt_index(&lines)?;
    let block = lines[..prompt].iter().rposition(|l| block_marker_line(l))?;
    Some(slice_from_line(content, &lines, block))
}

/// The last prompt line, unless a response block marker follows it (then the prompt is stale).
fn current_prompt_index(lines: &[&str]) -> Option<usize> {
    let prompt = lines.iter().rposition(|l| prompt_line(l))?;
    if lines[prompt + 1..].iter().any(|l| block_marker_line(l)) {
        return None;
    }
    Some(prompt)
}

fn prompt_line(line: &str) -> bool {
    line == "›" || line.starts_with("› ")
}

fn block_marker_line(line: &str) -> bool {
    line.starts_with(['•', '■', '✗', '✓'])
}

fn prompt_box_body(content: &str) -> Option<&str> {
    let lines: Vec<&str> = content.lines().collect();
    let top = prompt_box_top_border(&lines)?;
    let end = lines[top + 1..]
        .iter()
        .position(|l| is_horizontal_rule(l))
        .map_or(lines.len(), |rel| top + 1 + rel);
    Some(&content[line_start(content, &lines, top + 1)..line_start(content, &lines, end)])
}

fn above_prompt_box(content: &str) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    match prompt_box_top_border(&lines) {
        Some(top) => &content[..line_start(content, &lines, top)],
        None => content,
    }
}

fn after_last_horizontal_rule(content: &str) -> &str {
    let lines: Vec<&str> = content.lines().collect();
    match lines.iter().rposition(|l| is_horizontal_rule(l)) {
        Some(i) => slice_from_line(content, &lines, i + 1),
        None => content,
    }
}

fn last_non_empty_line(content: &str) -> &str {
    content
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .unwrap_or("")
}

/// Index of the upper of the last two horizontal rules.
fn prompt_box_top_border(lines: &[&str]) -> Option<usize> {
    lines
        .iter()
        .enumerate()
        .rev()
        .filter(|(_, l)| is_horizontal_rule(l))
        .nth(1)
        .map(|(i, _)| i)
}

fn is_horizontal_rule(line: &str) -> bool {
    let trimmed = line.trim();
    let rule_chars = trimmed.chars().take_while(|&c| c == '─').count();
    if rule_chars == 0 {
        return false;
    }
    let rest = trimmed
        .char_indices()
        .nth(rule_chars)
        .map_or("", |(i, _)| &trimmed[i..]);
    rest.trim_start().is_empty() || rule_chars >= 3
}

fn slice_from_line<'a>(content: &'a str, lines: &[&str], index: usize) -> &'a str {
    &content[line_start(content, lines, index)..]
}

fn line_start(content: &str, lines: &[&str], index: usize) -> usize {
    lines[..index.min(lines.len())]
        .iter()
        .map(|l| l.len() + 1)
        .sum::<usize>()
        .min(content.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sel(spec: &str, screen: &str) -> String {
        Region::parse(spec)
            .unwrap()
            .select(screen, None, None)
            .unwrap()
            .to_string()
    }

    #[test]
    fn parse_accepts_every_documented_name_and_rejects_the_rest() {
        for ok in [
            "whole_recent",
            "bottom_lines(3)",
            "bottom_non_empty_lines(8)",
            "top_non_empty_lines(20)",
            "after_last_prompt_marker",
            "before_current_prompt_marker",
            "whole_recent_without_current_prompt_marker",
            "current_prompt_block_marker",
            "after_current_prompt_block_marker",
            "prompt_box_body",
            "above_prompt_box",
            "last_non_empty_above_prompt_box",
            "after_last_horizontal_rule",
            "osc_title",
            "osc_progress",
            " whole_recent ",
        ] {
            assert!(Region::parse(ok).is_ok(), "{ok}");
        }
        for bad in [
            "",
            "nowhere",
            "bottom_lines(x)",
            "bottom_lines()",
            "top_non_empty_lines(0)",
            "top_non_empty_lines(07)",
            "top_non_empty_lines(65536)",
            "bottom_lines(3",
        ] {
            assert!(Region::parse(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn line_regions_slice_on_exact_boundaries() {
        let s = "a\n\nb\nc\n\n";
        assert_eq!(sel("bottom_lines(2)", s), "c\n\n");
        assert_eq!(sel("bottom_non_empty_lines(2)", s), "b\nc\n\n");
        assert_eq!(sel("top_non_empty_lines(2)", s), "a\n\nb\n");
        assert_eq!(sel("bottom_non_empty_lines(3)", "\n\n"), "");
        // Offsets are byte offsets: multi-byte CJK and box-drawing lines slice on char boundaries.
        let cjk = "上面\n\n中間\n\n下面\n";
        assert_eq!(sel("bottom_non_empty_lines(2)", cjk), "中間\n\n下面\n");
        assert_eq!(sel("top_non_empty_lines(2)", cjk), "上面\n\n中間\n");
        assert_eq!(sel("bottom_lines(1)", cjk), "下面\n");
    }

    #[test]
    fn prompt_regions_follow_the_stale_marker_rule() {
        let live = "• done\n› typed\n";
        assert_eq!(sel("after_last_prompt_marker", live), "");
        assert_eq!(sel("before_current_prompt_marker", live), "• done\n");
        assert_eq!(sel("current_prompt_block_marker", live), "• done");
        assert_eq!(
            sel("after_current_prompt_block_marker", live),
            "• done\n› typed\n"
        );
        assert_eq!(sel("whole_recent_without_current_prompt_marker", live), "");
        let stale = "› old\n• later\n";
        assert_eq!(sel("before_current_prompt_marker", stale), stale);
        assert_eq!(
            sel("whole_recent_without_current_prompt_marker", stale),
            stale
        );
        assert_eq!(sel("current_prompt_block_marker", stale), "");
    }

    #[test]
    fn prompt_box_regions_use_the_last_two_rules() {
        let s = "head\n────\nbody1\nbody2\n────\nfoot\n";
        assert_eq!(sel("prompt_box_body", s), "body1\nbody2\n");
        assert_eq!(sel("above_prompt_box", s), "head\n");
        assert_eq!(sel("last_non_empty_above_prompt_box", s), "head");
        assert_eq!(sel("after_last_horizontal_rule", s), "foot\n");
        assert_eq!(sel("prompt_box_body", "no rules\n"), "");
        assert_eq!(sel("above_prompt_box", "no rules\n"), "no rules\n");
    }

    #[test]
    fn osc_regions_keep_missing_distinct_from_empty() {
        let osc = Region::parse("osc_title").unwrap();
        assert_eq!(osc.select("x", None, Some("p")), None);
        assert_eq!(osc.select("x", Some(""), None), Some(""));
        let prog = Region::parse("osc_progress").unwrap();
        assert_eq!(prog.select("x", Some("t"), Some("4;3;")), Some("4;3;"));
    }
}
