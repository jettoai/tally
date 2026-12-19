//! The daily Tally CLI. Both ty and its tally symlink use the same dispatch.
mod ty_approval;
mod ty_clear;
mod ty_herdr;
mod ty_hooks;
mod ty_lifecycle;
mod ty_native;
mod ty_run;
mod ty_submit;
mod ty_wait;
mod ty_warning;
use std::ffi::{OsStr, OsString};
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use tally_session_send::{
    address, gemini,
    grammar::{self, Verb},
    label,
    result::{self, ErrorKind},
};

const GUIDE: &str = r#"usage: ty [command] [options]     tally is a compatibility alias

  ty                       Show remaining quota
  ty claude | ty cc        Launch Claude Code
  ty codex  | ty cx        Launch Codex
  ty ls                    List windows, native messaging and typing
  ty read t7 --lines 20    Read without typing

  ty msg t7 "Review this"  Native message, no keystrokes
  ty msg app/codex "Hi" --dry-run   Check the destination without sending
  ty submit t7 "Review"    Type into the composer and press Return
  ty submit t7 "Review" --async   Return a request ID
  ty restart t7            Request a restart of one Claude window
  ty switch t7 <account>   Request an account change for one window
  ty warning               Show Claude quota warning settings
  ty hooks check           Validate your local event hooks
  ty approval <provider>   Show approval capabilities
  ty wait <request-id>     Check this request only
  ty clear t7 --dry-run    Preview a smart context reset
  ty install | doctor | repair | uninstall   Manage integration

Use ty message or ty msg for the same native route. A queue is no receipt.
ty help <command>   ty help --all   ty --skill   ty --version
In zsh after compinit, enable Tab with source <(ty completion zsh)"#;

// Keep PATH intact for provider processes, but skip every symlink to this frontend.
fn backend() -> Command {
    // Xcode's standalone Dev frontend uses the same pinned helper as the Dev menu.
    #[cfg(debug_assertions)]
    if let Some(path) = option_env!("TALLY_DEV_BACKEND") {
        return Command::new(path);
    }
    let exe = std::env::current_exe()
        .and_then(std::fs::canonicalize)
        .unwrap_or_else(|_| {
            eprintln!("ty: cannot identify this executable.");
            std::process::exit(126)
        });
    let me = std::fs::metadata(&exe).unwrap_or_else(|_| {
        eprintln!("ty: cannot identify this executable.");
        std::process::exit(126)
    });
    // An app-bundled frontend always uses the backend from the same app version.
    if let Some(helpers) = exe.parent().filter(|p| {
        p.file_name() == Some(OsStr::new("Helpers"))
            && p.parent().and_then(|p| p.file_name()) == Some(OsStr::new("Contents"))
            && p.parent()
                .and_then(|p| p.parent())
                .is_some_and(|p| p.extension() == Some(OsStr::new("app")))
    }) {
        let path = helpers.join("tally");
        if let Ok(m) = path.metadata() {
            if m.is_file() && m.mode() & 0o111 != 0 && (m.dev(), m.ino()) != (me.dev(), me.ino()) {
                return Command::new(path);
            }
        }
        eprintln!("ty: missing Tally backend in the app bundle.");
        std::process::exit(127)
    }
    for dir in std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()) {
        if !dir.is_absolute() {
            continue;
        }
        let path = dir.join("tally");
        if let Ok(m) = path.metadata() {
            if m.is_file() && m.mode() & 0o111 != 0 && (m.dev(), m.ino()) != (me.dev(), me.ino()) {
                return Command::new(path);
            }
        }
    }
    eprintln!("ty: missing Tally backend. Install the app CLI and check PATH.");
    std::process::exit(127)
}

const SEND: &str = r#"usage: ty send <address|project/provider> [options] [--] <one line>

  ty send t7 "Review the changes"
  ty send app/claude "Summarize the result" --wait --timeout 90 --json
  ty send app/codex -- "--help"

Types a line and presses Return. Quote text with spaces. Use -- before literal flags.
--wait waits for the turn, --timeout takes 1 to 900 seconds, --result-text adds
the reply to --wait --json. Use --no-queue for immediate delivery only.
Use ty ls for targets, ty help session send for the full transport rules."#;

const READ: &str = "usage: ty read <address> [--lines 1-200] [--history 0-800] [--json]\nUse an address such as t7 from ty ls. No input is sent.";
const LS: &str = "usage: ty ls [--all] [--json]\nList supervised windows and addresses. --all also shows external agents.";
const CC: &str = "usage: ty claude | ty cc [args...]\nLaunch Claude Code. Use ty cc --account <name> to pick an account.";
const CX: &str = "usage: ty codex | ty cx [args...]\nLaunch Codex. Use ty cx resume <UUID> to resume a conversation.";
const COMPLETION: &str = include_str!("ty.zsh");

#[derive(Debug, PartialEq)]
enum Action {
    Print(&'static str),
    Hooks(Vec<String>),
    Warning(Vec<String>),
    Approval(ty_approval::Query),
    Targets(bool),
    NativeTargets,
    Submit(Vec<OsString>),
    Clear(Vec<OsString>),
    Wait(Vec<OsString>),
    Lifecycle(String, Vec<OsString>),
    Native(Vec<OsString>),
    List(bool, bool),
    Exec(Vec<OsString>),
    Error(String, bool),
}

// Completions are data only. Do not offer a command, a disabled destination,
// or a label that zsh could interpret as syntax.
fn targets(data: &[u8], sending: bool, native: bool) -> Vec<String> {
    let mut result = Vec::new();
    let Ok(doc) = serde_json::from_slice::<serde_json::Value>(data) else {
        return result;
    };
    let Some(windows) = doc["windows"].as_array() else {
        return result;
    };
    for w in windows {
        if sending
            && (w["isSelf"] != false
                || if native {
                    w["messageVia"].is_null()
                } else {
                    !w["sendVia"]
                        .as_array()
                        .is_some_and(|v| v.iter().any(|s| s == "type"))
                })
        {
            continue;
        }
        if let Some(addr) = w["address"]
            .as_str()
            .filter(|a| address::parse(a).is_some())
        {
            result.push(addr.to_owned());
        }
        if sending {
            if let Some(name) = w["label"].as_str().filter(|s| {
                label::valid(s)
                    && !s.starts_with('-')
                    && s.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-/#".contains(&b))
            }) {
                result.push(name.to_owned());
            }
        }
    }
    result
}

fn help_for(word: &str) -> Option<&'static str> {
    match word {
        "install" | "doctor" | "repair" | "uninstall" => Some(ty_lifecycle::HELP),
        "cc" | "claude" => Some(CC),
        "cx" | "codex" => Some(CX),
        "start" => Some("usage: ty start [--provider <provider>] [args...]\nLaunch the project's default provider, or select one explicitly."),
        "resume" => Some("usage: ty resume [session-id] [args...]\nResume a conversation in this directory."),
        "msg" | "message" => Some(ty_native::HELP),
        "ls" => Some(LS),
        "warning" => Some(ty_warning::HELP),
        "restart" => Some("usage: ty restart <address> [--json]\nQueue a restart of exactly one Claude session. A queued request does not confirm the new process."),
        "switch" => Some("usage: ty switch <address> <account|--auto> [--json]\nRequest an account switch. Use ty account for current-session controls."),
        "hooks" => Some("usage: ty hooks list | check | test <event> [--run] [--provider claude|codex]\nRead ~/.tally/hooks.json. Only test --run executes a local hook."),
        "approval" => Some(ty_approval::HELP),
        "submit" => Some(ty_submit::HELP),
        "clear" => Some(ty_clear::HELP),
        "wait" => Some(ty_wait::HELP),
        "send" => Some(SEND),
        "read" => Some(READ),
        _ => None,
    }
}

fn send(args: &[OsString]) -> Action {
    let json = args
        .iter()
        .take_while(|a| *a != "--")
        .any(|a| a == "--json");
    let fail = |msg: &str| Action::Error(format!("{msg} See 'ty help send'."), json);
    let Some((target, rest)) = args.split_first() else {
        return fail("Provide a target from 'ty ls' and a message.");
    };
    // Keep the original provider-first syntax, but never interpret a missing message
    // in a shortcut as permission to press Return in the caller's own terminal.
    let provider = matches!(target.to_str(), Some("claude" | "codex"));
    if target == "gemini" {
        let Some(words) = rest
            .iter()
            .map(|s| s.to_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>()
        else {
            return fail("Use UTF-8 text.");
        };
        match gemini::parse(&words) {
            Ok(line) if line.text.trim().is_empty() => {
                return fail("A message is required. Nothing was sent.")
            }
            Err((reason, _)) => return fail(&reason),
            _ => {}
        }
        return Action::Exec([&[OsString::from("send")][..], args].concat());
    }
    let (verb, mut command) = if provider {
        (Verb::Provider, vec!["send".into(), target.clone()])
    } else {
        (
            Verb::Session,
            vec![
                "session".into(),
                "send".into(),
                "--target".into(),
                target.clone(),
            ],
        )
    };
    command.extend_from_slice(rest);
    let start = if provider { 1 } else { 2 };
    let Some(words) = command[start..]
        .iter()
        .map(|s| s.to_str().map(str::to_owned))
        .collect::<Option<Vec<_>>>()
    else {
        return fail("Use UTF-8 text.");
    };
    let parsed = match grammar::parse(verb, &words) {
        Ok(p) => p,
        Err(e) => {
            return fail(e.target_problem.as_ref().map_or(
                "Check the target and options. Quote a multiword message.",
                |r| r.message.as_str(),
            ))
        }
    };
    if provider && parsed.session.is_none() && parsed.project.is_none() && parsed.target.is_none() {
        return fail("Specify a target explicitly. For the current session use 'ty type'.");
    }
    if parsed.word.as_deref().is_none_or(|s| s.trim().is_empty()) {
        return fail("A message is required. Nothing was sent.");
    }
    Action::Exec(command)
}

fn route(mut args: Vec<OsString>) -> Action {
    use Action::*;
    let Some(word) = args.first().and_then(|s| s.to_str()) else {
        return Exec(args);
    };
    let tail = &args[1..];
    let first = tail.first().and_then(|s| s.to_str());
    let flag = |a: &OsStr| a == "-h" || a == "--help";
    if word == "help" && tail.len() == 1 {
        if let Some(guide) = first.and_then(help_for) {
            return Print(guide);
        }
    }
    if let Some(guide) = help_for(word) {
        let asked = if matches!(
            word,
            "start" | "resume" | "install" | "doctor" | "repair" | "uninstall"
        ) {
            tail.len() == 1 && flag(&tail[0])
        } else {
            tail.iter().take_while(|a| *a != "--").any(|a| flag(a))
        };
        if asked {
            return Print(guide);
        }
    }
    match word {
        "-h" | "--help" => return Print(GUIDE),
        "help" if tail.is_empty() || (tail.len() == 1 && flag(&tail[0])) => return Print(GUIDE),
        "--skill" if tail.is_empty() => return Print(include_str!("ty_skill.md")),
        "--skill" if tail.len() == 1 && tail[0] == "--all" => {
            args.pop();
        }
        "--version" if tail.is_empty() => {
            return Print(concat!("ty ", env!("CARGO_PKG_VERSION"), " (Tally CLI)"))
        }
        "help" if first == Some("message") && tail.len() == 2 && tail[1] == "--all" => {
            args.pop();
        }
        "completion"
            if first == Some("targets")
                && tail.len() == 2
                && (tail[1] == "msg" || tail[1] == "message") =>
        {
            return NativeTargets
        }
        "completion" if first == Some("zsh") && tail.len() == 1 => return Print(COMPLETION),
        "completion" if first == Some("backend-zsh") && tail.len() == 1 => args[1] = "zsh".into(),
        "completion"
            if first == Some("targets")
                && tail.len() == 2
                && (tail[1] == "read"
                    || tail[1] == "send"
                    || tail[1] == "submit"
                    || tail[1] == "clear"
                    || tail[1] == "restart"
                    || tail[1] == "switch") =>
        {
            return Targets(tail[1] == "send" || tail[1] == "submit" || tail[1] == "clear")
        }
        "--json" if tail.is_empty() => args.insert(0, "status".into()),
        "warning" => {
            return Warning(
                tail.iter()
                    .map(|v| v.to_string_lossy().into_owned())
                    .collect(),
            )
        }
        "restart" | "switch"
            if word == "restart"
                || first.and_then(address::parse).is_some()
                || (tail.len() >= 2
                    && !tail[0].to_string_lossy().starts_with('-')
                    && tail[1] != "--session"
                    && tail[1] != "--project") =>
        {
            let json = tail.last().is_some_and(|s| s == "--json");
            let n = if word == "restart" { 1 } else { 2 };
            if tail.len() != n + usize::from(json)
                || first.and_then(address::parse).is_none()
                || (n == 2
                    && !tail[1]
                        .to_str()
                        .is_some_and(|a| a == "--auto" || (!a.is_empty() && !a.starts_with('-'))))
            {
                return Error(help_for(word).unwrap().into(), json);
            }
            let mut forwarded = if n == 1 {
                vec![OsString::from("reload")]
            } else {
                vec!["account".into(), tail[1].clone()]
            };
            forwarded.extend(["--session".into(), tail[0].clone()]);
            if json {
                forwarded.push("--json".into());
            }
            return Exec(forwarded);
        }
        "hooks" => {
            return Hooks(
                tail.iter()
                    .map(|v| v.to_string_lossy().into_owned())
                    .collect(),
            )
        }
        "approval" => {
            return ty_approval::parse(tail).map(Approval).unwrap_or_else(|| {
                Error(ty_approval::HELP.into(), tail.iter().any(|a| a == "--json"))
            })
        }
        "ls" => {
            if tail.iter().any(|v| v != "--json" && v != "--all") {
                return Error(LS.into(), false);
            }
            return List(
                tail.iter().any(|v| v == "--all"),
                tail.iter().any(|v| v == "--json"),
            );
        }
        "cc" => args[0] = "claude".into(),
        "cx" => args[0] = "codex".into(),
        "msg" | "message" => {
            let target_flag = tail
                .iter()
                .take_while(|v| *v != "--")
                .any(|v| v == "--target");
            if !matches!(first, Some("claude" | "codex")) || target_flag {
                return Native(tail.to_owned());
            }
            args[0] = "message".into();
        }
        "install" | "doctor" | "repair" | "uninstall" => {
            return Lifecycle(word.to_owned(), tail.to_vec())
        }
        "submit" => return Submit(tail.to_vec()),
        "clear" => return Clear(tail.to_vec()),
        "wait" => return Wait(tail.to_vec()),
        "send" => return send(tail),
        "read" if tail.is_empty() => return Error(READ.into(), false),
        "read" if first.is_some_and(|a| !a.starts_with('-')) => args.insert(1, "--target".into()),
        _ => {}
    }
    Exec(args)
}

fn main() {
    match route(std::env::args_os().skip(1).collect()) {
        Action::Warning(args) => std::process::exit(ty_warning::run(&args)),
        Action::Hooks(args) => std::process::exit(ty_hooks::run(&args)),
        Action::Approval(query) => query.print(),
        Action::Print(text) => println!("{}", text.trim_end()),
        Action::Lifecycle(verb, args) => ty_lifecycle::run(&verb, &args),
        Action::Submit(args) => ty_run::submit(&args),
        Action::Wait(args) => ty_wait::wait(&args),
        Action::Clear(args) => ty_clear::clear(&args),
        Action::Native(args) => forward(ty_native::message(&args)),
        Action::List(all, json) => ty_native::list(all, json),
        Action::NativeTargets => {
            if let Ok(doc) = ty_native::roster(false) {
                for target in targets(doc.to_string().as_bytes(), true, true) {
                    println!("{target}");
                }
            }
        }
        Action::Targets(sending) => {
            if let Ok(out) = backend()
                .args(["session", "list", "--json"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
            {
                if out.status.success() {
                    for target in targets(&out.stdout, sending, false) {
                        println!("{target}");
                    }
                }
            }
        }
        Action::Error(message, json) => {
            if json {
                println!(
                    "{}",
                    result::refused(ErrorKind::Usage, message, "type", vec![], None).to_json()
                );
            } else {
                eprintln!("ty: {message}");
            }
            std::process::exit(2)
        }
        Action::Exec(args) => {
            // Older installations answer an unknown topic with hundreds of lines
            // and a zero exit. Ask the installed help gate before delegating.
            if args.first().is_some_and(|word| word == "help")
                && args[1..] != [OsString::from("--all")]
            {
                let probe = backend()
                    .args(["__help-paths", "--probe"])
                    .args(&args)
                    .stdin(Stdio::null())
                    .stderr(Stdio::null())
                    .output();
                if probe.is_ok_and(|out| out.status.success() && out.stdout == b"fallthrough\n") {
                    eprintln!("ty: unknown help topic. See 'ty help' or 'ty help --all'.");
                    std::process::exit(2);
                }
            }
            forward(args)
        }
    }
}

fn forward(args: Vec<OsString>) -> ! {
    let mut command = backend();
    command.args(&args);
    if let Some(code) = ty_herdr::attach(&args, &mut command) {
        std::process::exit(code);
    }
    let error = command.exec();
    eprintln!("ty: cannot start tally. Check the Tally CLI installation and PATH ({error}).");
    std::process::exit(if error.kind() == std::io::ErrorKind::NotFound {
        127
    } else {
        126
    })
}

#[cfg(test)]
#[path = "ty_tests.rs"]
mod tests;
