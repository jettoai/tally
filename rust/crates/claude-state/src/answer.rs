//! The answer a completed `--wait` turn gave, for `--result-text`: the last text the judged turn wrote,
//! capped, never anything from the turn before or after it. Where it is taken from is the turn judge's
//! own attribution (`ClaudeTurn` follows the prompt's parent chain, `CodexTurn` the bound `turn_id`);
//! nothing here looks at a file.
//! NAMED BLIND SPOTS. Claude writes one record per content block: "the last answer" is the last record
//! that holds a text block, not a whole message. The cap keeps the START of the text.

use serde::Serialize;
use serde_json::Value;

/// The most bytes of text a result carries.
pub const RESULT_TEXT_MAX: usize = 4096;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ResultText {
    pub text: String,
    /// The kind of record it came from (`claude_transcript`, `codex_rollout`), never a path.
    pub source: &'static str,
    pub truncated: bool,
}

/// `text` cut to at most `RESULT_TEXT_MAX` bytes on a character boundary, and whether it was cut.
pub(crate) fn cap(text: &str) -> (String, bool) {
    if text.len() <= RESULT_TEXT_MAX {
        return (text.to_string(), false);
    }
    let mut end = RESULT_TEXT_MAX;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    (text[..end].to_string(), true)
}

/// The text blocks of one Claude assistant record joined by a newline; None when it has none
/// (thinking and tool calls are not an answer).
pub(crate) fn claude_text(v: &Value) -> Option<String> {
    let parts: Vec<&str> = v["message"]["content"].as_array()?.iter().filter(|b| b["type"] == "text").filter_map(|b| b["text"].as_str()).collect();
    (!parts.is_empty()).then(|| parts.join("\n"))
}
