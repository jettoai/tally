//! Join a supervised window to its native address. Never turn a failed message into keystrokes.
use crate::{address, backend, grammar, label, result, ErrorKind, Verb};
use serde_json::{json, Value};
use std::{ffi::OsString, path::Path, process::Stdio};

pub const HELP: &str = r#"usage: ty msg <address|project/provider> [--dry-run] [--json] (<text> | --file <absolute-path>)

  ty msg t7 "Review this" --dry-run
  ty message app/codex "Review this"
  ty msg app/claude -- "--help"

Uses the Claude socket or Codex thread queue. No typing, Return or fallback.
A Claude write does not confirm receipt; a Codex message does once Codex starts a turn on it. Use ty ls to check MSG.
The full provider syntax also works, e.g. ty message codex --target t7 "Review this".
For explicit socket or thread options use ty help message --all."#;

const UNBOUND: &str = "No verified native address. Start a conversation in that window and check 'ty ls'; 'tally session list' says why a window has none (no_thread_yet, root_rejected, binding_stale, child_gone, rollout_missing).";
const STALE: &str = "The session binding changed. Check 'ty ls' and try again.";
type Failure = (ErrorKind, &'static str);
type Check<T> = Result<T, Failure>;

pub(crate) fn read(args: &[&str]) -> Check<Value> {
    let fail = (
        ErrorKind::TargetUnavailable,
        "Could not read the Tally session inventory.",
    );
    let out = backend()
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|_| fail)?;
    if !out.status.success() {
        return Err(fail);
    }
    let doc: Value = serde_json::from_slice(&out.stdout).map_err(|_| fail)?;
    if doc["version"] != 1 {
        return Err(fail);
    }
    Ok(doc)
}

fn windows(doc: &Value) -> Check<&Vec<Value>> {
    doc["windows"]
        .as_array()
        .ok_or((ErrorKind::TargetUnavailable, "Missing window list."))
}

pub(crate) fn lookup<'a>(doc: &'a Value, name: &str) -> Check<&'a Value> {
    let mut matches = windows(doc)?
        .iter()
        .filter(|w| w["address"] == name || w["label"] == name);
    let row = matches.next().ok_or((
        ErrorKind::NotFound,
        "Window not found. Choose an address from 'ty ls'.",
    ))?;
    if matches.next().is_some() {
        return Err((
            ErrorKind::AmbiguousTarget,
            "Several windows match. Use a short address from 'ty ls'.",
        ));
    }
    Ok(row)
}

pub(crate) fn capability(w: &Value, cap: &str) -> bool {
    w["sendVia"]
        .as_array()
        .is_some_and(|v| v.iter().any(|c| c == cap))
}

#[derive(PartialEq, Debug)]
enum Route {
    Claude,
    Codex(String, String),
}

fn binding(w: &Value, status: &Value) -> Check<Route> {
    let no = (ErrorKind::UnsupportedTransport, UNBOUND);
    let addr = w["address"]
        .as_str()
        .filter(|a| address::parse(a).is_some())
        .ok_or(no)?;
    if w["provider"] == "claude" && capability(w, "native_message") {
        return Ok(Route::Claude);
    }
    if w["provider"] != "codex" {
        return Err(no);
    }
    let mut rows = status["sessions"]
        .as_array()
        .ok_or(no)?
        .iter()
        .filter(|s| s["address"] == addr);
    let s = rows.next().ok_or(no)?;
    if rows.next().is_some()
        || s["supervised"] != true
        || s["provider"] != "codex"
        || ["pid", "supervisorPid"]
            .iter()
            .any(|&key| w[key].as_u64().unwrap_or(0) == 0 || w[key] != s[key])
    {
        return Err((ErrorKind::StaleTarget, STALE));
    }
    // The one judgement is the backend's (`codex_route`, published as sendCapabilities): no second copy here.
    if !s["sendCapabilities"]
        .as_array()
        .is_some_and(|caps| caps.iter().any(|c| c == "native_message"))
    {
        return Err(no);
    }
    let home = s["home"]
        .as_str()
        .filter(|x| Path::new(x).is_absolute())
        .ok_or(no)?;
    let thread = s["transcriptSessionID"]
        .as_str()
        .filter(|x| {
            x.len() == 36
                && x.bytes().enumerate().all(|(i, b)| {
                    if matches!(i, 8 | 13 | 18 | 23) {
                        b == b'-'
                    } else {
                        b.is_ascii_hexdigit()
                    }
                })
        })
        .ok_or(no)?;
    Ok(Route::Codex(home.into(), thread.into()))
}

fn request(args: &[OsString]) -> Check<grammar::Parsed> {
    let usage = (
        ErrorKind::Usage,
        "Use 'ty msg <address> <text>' or 'ty help msg'.",
    );
    let words: Vec<String> = args
        .iter()
        .map(|v| v.to_str().map(str::to_owned).ok_or(usage))
        .collect::<Check<_>>()?;
    let (name, rest) = words.split_first().ok_or(usage)?;
    let positional = !matches!(name.as_str(), "claude" | "codex");
    let spec = if positional {
        if name.starts_with('-') || (address::parse(name).is_none() && !label::valid(name)) {
            return Err(usage);
        }
        [
            vec!["claude".into(), "--target".into(), name.clone()],
            rest.to_vec(),
        ]
        .concat()
    } else {
        words
    };
    let mut p = grammar::parse(Verb::Message, &spec).map_err(|_| usage)?;
    if positional {
        p.lead = None;
    }
    if p.target.is_none()
        || p.session.is_some()
        || p.project.is_some()
        || p.word.is_some() == p.file.is_some()
        || p.word.as_ref().is_some_and(|v| v.trim().is_empty())
        || p.file.as_ref().is_some_and(|v| !Path::new(v).is_absolute())
    {
        return Err(usage);
    }
    Ok(p)
}

fn prepare(p: &grammar::Parsed) -> Check<(Vec<String>, result::TargetInfo)> {
    let doc = read(&["session", "list", "--json"])?;
    let row = lookup(&doc, p.target.as_deref().unwrap_or_default())?;
    if p.lead
        .as_ref()
        .is_some_and(|lead| row["provider"] != lead.as_str())
    {
        return Err((
            ErrorKind::ProviderMismatch,
            "The target belongs to a different provider.",
        ));
    }
    let status = || read(&["status", "--json"]);
    let snapshot = if row["provider"] == "codex" {
        status()?
    } else {
        Value::Null
    };
    let route = binding(row, &snapshot)?;
    let mut command = vec!["message".to_owned()];
    match &route {
        Route::Claude => {
            command.extend([
                "claude".into(),
                "--target".into(),
                row["address"].as_str().unwrap().into(),
            ]);
            if p.json || (p.lead.is_none() && !p.dry_run) {
                command.push("--json".into());
            }
        }
        Route::Codex(home, thread) => {
            // Pin the verified pair. Never re-resolve a name to a different recipient on retry.
            if binding(row, &status()?)? != route {
                return Err((ErrorKind::StaleTarget, STALE));
            }
            command.extend([
                "codex".into(),
                "--home".into(),
                home.clone(),
                "--thread".into(),
                thread.clone(),
            ]);
        }
    }
    if p.dry_run {
        command.push("--dry-run".into());
    }
    if let Some(file) = &p.file {
        command.extend(["--file".into(), file.clone()]);
    }
    if let Some(text) = &p.word {
        command.extend(["--".into(), text.clone()]);
    }
    let target = result::TargetInfo::local(
        row["address"].as_str().map(Into::into),
        row["provider"].as_str().map(Into::into),
        None,
    )
    .listed(cell(&row["label"]), row["isSelf"] == true);
    Ok((command, target))
}

fn fail((kind, message): Failure, json: bool) -> ! {
    if json {
        println!(
            "{}",
            result::refused(kind, message.into(), "native_message", vec![], None).to_json()
        );
    } else {
        eprintln!("ty: {message}");
    }
    std::process::exit(kind.exit_code())
}

pub fn message(args: &[OsString]) -> Vec<OsString> {
    let json = args
        .iter()
        .take_while(|a| *a != "--")
        .any(|a| a == "--json");
    let p = request(args).unwrap_or_else(|err| fail(err, json));
    let (command, target) = prepare(&p).unwrap_or_else(|err| fail(err, json));
    if command[1] == "codex" {
        codex(&command, target, p.dry_run, json);
    }
    if (json || p.lead.is_none()) && !p.dry_run {
        crate::ty_run::claude(&command, json);
    }
    command.into_iter().map(Into::into).collect()
}

// The explicit Codex backend returns private addressing metadata. Present only
// the public window identity and the same receipt fields as the Claude route.
fn codex(command: &[String], target: result::TargetInfo, dry: bool, json: bool) -> ! {
    let out = backend()
        .args(command)
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output()
        .unwrap_or_else(|_| {
            fail(
                (
                    ErrorKind::TargetUnavailable,
                    "Could not run the native message backend.",
                ),
                json,
            )
        });
    let info = serde_json::from_slice::<Value>(&out.stdout).unwrap_or(Value::Null);
    let verified = out.status.success()
        && info["provider"] == "codex"
        && info["dryRun"] == dry
        && if dry {
            info["state"] == "dry-run"
        } else {
            info["state"] == "native-exited" && info["nativeExitCode"] == 0
        };
    let addr = target.address.as_deref().unwrap_or("-").to_owned();
    // `received` only when the backend read the message back from the target's own rollout.
    let received = verified && !dry && info["received"] == true;
    let mut doc = if dry {
        result::looked(Some(target), "native_message", "dry-run")
    } else {
        result::sent(
            Some(target),
            "native_message",
            if verified { "queued" } else { "unconfirmed" },
            result::receipt("codex", received),
        )
    };
    if !verified {
        doc.error = Some(result::ErrorInfo {
            kind: "backend_failed",
            message: "Native result could not be confirmed. Check the destination before retrying."
                .into(),
            candidates: vec![],
        });
    }
    if !dry {
        crate::ty_run::save(
            &serde_json::to_value(&doc).unwrap(),
            if verified { 0 } else { 1 },
        );
    }
    if json {
        println!("{}", doc.to_json());
    } else if !verified {
        eprintln!(
            "ty: native result could not be confirmed. Check the destination before retrying."
        );
    } else if dry {
        println!("{addr}  Codex queue verified. Dry run only, nothing sent.");
    } else if received {
        println!(
            "{addr}  Delivered: Codex started a turn on it. Request {}",
            doc.request_id
        );
    } else {
        println!(
            "{addr}  Queued in Codex. Not yet taken (receipt pending). Request {}",
            doc.request_id
        );
    }
    std::process::exit(if verified {
        0
    } else {
        out.status.code().filter(|&c| c != 0).unwrap_or(1)
    })
}

pub fn roster(all: bool) -> Check<Value> {
    let mut args = vec!["session", "list"];
    if all {
        args.push("--all");
    }
    args.push("--json");
    let mut doc = read(&args)?;
    let status = if windows(&doc)?.iter().any(|w| w["provider"] == "codex") {
        read(&["status", "--json"]).unwrap_or(Value::Null)
    } else {
        Value::Null
    };
    for w in doc["windows"].as_array_mut().unwrap() {
        w["messageVia"] = match binding(w, &status) {
            Ok(Route::Claude) => json!("socket"),
            Ok(Route::Codex(..)) => json!("queue"),
            Err(_) => Value::Null,
        };
    }
    Ok(doc)
}

fn cell(v: &Value) -> String {
    v.as_str()
        .unwrap_or("-")
        .chars()
        .filter(|c| !c.is_control())
        .collect()
}

pub fn list(all: bool, json: bool) {
    let doc = roster(all).unwrap_or_else(|e| fail(e, json));
    if json {
        println!("{doc}");
        return;
    }
    println!(
        "{:<6} {:<26} {:<10} {:<7} {:<5} DIRECTORY",
        "ADDR", "WINDOW", "STATE", "MSG", "TYPE"
    );
    for w in windows(&doc).unwrap() {
        println!(
            "{:<6} {:<26} {:<10} {:<7} {:<5} {}",
            cell(&w["address"]),
            cell(&w["label"]),
            cell(&w["state"]),
            cell(&w["messageVia"]),
            if capability(w, "type") {
                "yes"
            } else if capability(w, "type_first_prompt") {
                "first"
            } else {
                "-"
            },
            cell(&w["directory"])
        );
    }
    if let Some(rows) = doc["external"].as_array() {
        for row in rows {
            println!("     external   {}", cell(&row["name"]));
        }
    }
    println!("MSG  ty msg <addr> \"text\" uses a socket or queue. TYPE  ty send types and presses Return.");
    if windows(&doc)
        .unwrap()
        .iter()
        .any(|w| w["messageVia"].is_null())
    {
        println!("-    {UNBOUND}");
    }
}
