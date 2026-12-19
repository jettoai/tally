//! Validate and prepare a composer-only submission; never perform the write here.
use crate::{address, grammar, label, ty_native, Verb};
use serde_json::Value;
use std::ffi::OsString;
use tally_session_send::result::ErrorKind;

type Failure = (ErrorKind, &'static str);
const USAGE: Failure = (
    ErrorKind::Usage,
    "Use 'ty submit <address|project/provider> <text>' or 'ty help submit'.",
);
pub const HELP: &str = "usage: ty submit <address|project/provider> <text> [--dry-run] [--json] [--wait [--timeout <seconds>] | --async] [--no-queue] [--if idle]\n\nTypes into the composer and presses Return. Dialogs are never answered. Without --wait, the line is withdrawn if it cannot be typed promptly. Use ty clear for clearing a session. --if idle requires verified idle with no unseen result and uses --no-queue. It cannot be combined with --wait or --async. --async returns an ID for ty wait. Use ty msg for native messaging.";

pub struct Plan {
    pub argv: Vec<String>,
    pub json: bool,
    pub asynchronous: bool,
    pub dry: bool,
    pub address: String,
    pub provider: String,
}

struct Request {
    parsed: grammar::Parsed,
    asynchronous: bool,
    dry: bool,
    idle: bool,
}
fn request(args: &[OsString]) -> Result<Request, Failure> {
    let words: Vec<String> = args
        .iter()
        .map(|x| x.to_str().map(str::to_owned).ok_or(USAGE))
        .collect::<Result<_, _>>()?;
    let (name, rest) = words.split_first().ok_or(USAGE)?;
    if address::parse(name).is_none() && !label::valid(name) {
        return Err(USAGE);
    }
    let mut input = vec!["--target".into(), name.clone()];
    let (mut dry, mut asynchronous, mut idle, mut literal) = (false, false, false, false);
    let mut i = 0;
    while i < rest.len() {
        let s = &rest[i];
        if !literal {
            match s.as_str() {
                "--" => literal = true,
                "--dry-run" => {
                    if dry {
                        return Err(USAGE);
                    }
                    dry = true;
                    i += 1;
                    continue;
                }
                "--async" => {
                    if asynchronous {
                        return Err(USAGE);
                    }
                    asynchronous = true;
                    i += 1;
                    continue;
                }
                "--if" => {
                    if idle || rest.get(i + 1).map(String::as_str) != Some("idle") {
                        return Err(USAGE);
                    }
                    idle = true;
                    i += 2;
                    continue;
                }
                "--target" | "--session" | "--project" | "--provider" | "--composer-only"
                | "--result-text" => return Err(USAGE),
                _ => {}
            }
        }
        input.push(s.clone());
        i += 1;
    }
    if asynchronous {
        input.insert(0, "--wait".into());
    }
    let parsed = grammar::parse(Verb::Session, &input).map_err(|_| USAGE)?;
    if idle && parsed.wait_secs.is_some() {
        return Err(USAGE);
    }
    let text = parsed.word.as_deref().ok_or(USAGE)?;
    if text
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{200b}')
        .is_empty()
        || text.len() > 200
        || text.chars().any(char::is_control)
    {
        return Err(USAGE);
    }
    let command = text
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{200b}')
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(command.as_str(), "/clear" | "/reset" | "/new") {
        return Err((ErrorKind::Usage, "Use 'ty clear' to clear a session."));
    }
    if command.starts_with('/') && parsed.wait_secs.is_some() {
        return Err((
            ErrorKind::Usage,
            "Slash commands cannot use --wait or --async.",
        ));
    }
    Ok(Request {
        parsed,
        asynchronous,
        dry,
        idle,
    })
}

fn assemble(req: Request, doc: &Value) -> Result<Plan, Failure> {
    let row = ty_native::lookup(doc, req.parsed.target.as_deref().unwrap_or_default())?;
    let addr = row["address"]
        .as_str()
        .filter(|a| address::parse(a).is_some())
        .ok_or((
            ErrorKind::TargetUnavailable,
            "Window has no valid short address.",
        ))?;
    // A malformed roster must never turn a unique name into an ambiguous short address.
    if doc["windows"]
        .as_array()
        .is_none_or(|rows| rows.iter().filter(|w| w["address"] == addr).count() != 1)
    {
        return Err((ErrorKind::AmbiguousTarget, "Window address is not unique."));
    }
    let provider = row["provider"]
        .as_str()
        .filter(|p| *p == "claude" || *p == "codex")
        .ok_or((ErrorKind::UnsupportedTransport, "Unsupported provider."))?;
    if !ty_native::capability(row, "type") {
        return Err((
            ErrorKind::UnsupportedTransport,
            "This window cannot accept typed submissions.",
        ));
    }
    let text = req.parsed.word.as_ref().unwrap();
    if provider == "codex" && tally_session_send::preflight::codex_prompt_problem(text).is_some() {
        return Err((
            ErrorKind::Usage,
            "Enter Codex slash and shell commands in its own UI.",
        ));
    }
    if !matches!(row["state"].as_str(), Some("idle" | "working")) {
        return Err((
            ErrorKind::TargetBusy,
            "Window is blocked or its state is unknown. Check ty ls.",
        ));
    }
    if req.idle
        && (row["state"] != "idle"
            || row["stateSource"].as_str()
                != Some(if provider == "claude" {
                    "claude_native"
                } else {
                    "codex_native"
                })
            || row["doneUnseen"] != false)
    {
        return Err((
            ErrorKind::TargetBusy,
            "Window is not confirmed idle and seen.",
        ));
    }
    let mut argv = vec![
        "session".into(),
        "send".into(),
        "--target".into(),
        addr.into(),
        "--composer-only".into(),
        "--json".into(),
    ];
    if let Some(secs) = req.parsed.wait_secs {
        argv.extend(["--wait".into(), "--timeout".into(), secs.to_string()]);
    } else {
        argv.push("--no-queue".into());
    }
    argv.extend(["--".into(), text.clone()]);
    Ok(Plan {
        argv,
        json: req.parsed.json,
        asynchronous: req.asynchronous,
        dry: req.dry,
        address: addr.into(),
        provider: provider.into(),
    })
}
pub fn prepare(args: &[OsString]) -> Result<Plan, Failure> {
    let req = request(args)?;
    let doc = ty_native::read(&["session", "list", "--json"])?;
    assemble(req, &doc)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn args(words: &[&str]) -> Vec<OsString> {
        words.iter().map(OsString::from).collect()
    }
    fn doc() -> Value {
        json!({"windows":[{"address":"t7","label":"app/claude","provider":"claude","state":"idle","stateSource":"claude_native","doneUnseen":false,"sendVia":["type"]}]})
    }
    #[test]
    fn assembles_pinned_composer_request() {
        let plan = assemble(
            request(&args(&["app/claude", "hello", "--if", "idle"])).unwrap(),
            &doc(),
        )
        .unwrap();
        assert_eq!(
            plan.argv,
            [
                "session",
                "send",
                "--target",
                "t7",
                "--composer-only",
                "--json",
                "--no-queue",
                "--",
                "hello"
            ]
        );
        let plan = assemble(
            request(&args(&["t7", "hello", "--async", "--timeout", "5"])).unwrap(),
            &doc(),
        )
        .unwrap();
        assert!(plan.asynchronous);
        assert!(plan.argv.windows(2).any(|w| w == ["--timeout", "5"]));
        assert!(!plan.argv.contains(&"--no-queue".into()));
    }
    #[test]
    fn refuses_invalid_and_uncertain_requests() {
        for words in [
            vec!["t7", ""],
            vec!["t7", "a\nb"],
            vec!["t7", "/clear"],
            vec!["t7", "/compact", "--wait"],
            vec!["t7", "hi", "--if", "idle", "--wait"],
            vec!["t7", "hi", "--target", "t8"],
            vec!["t7", "hi", "--json", "--json"],
            vec!["t7", "hi", "--wait", "--no-queue"],
        ] {
            assert!(request(&args(&words)).is_err(), "{words:?}");
        }
        let mut d = doc();
        d["windows"][0]["doneUnseen"] = json!(true);
        assert!(assemble(request(&args(&["t7", "hi", "--if", "idle"])).unwrap(), &d).is_err());
        d["windows"][0]["provider"] = json!("codex");
        assert!(assemble(request(&args(&["t7", "/compact"])).unwrap(), &d).is_err());
    }
}
