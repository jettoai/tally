//! `parity_probe settings <root> <op> [args...]`: the Rust side of the settings mode. It runs one
//! removal on the file tree under <root> and prints what the Swift oracle
//! (tests/rmparity/settings/main.swift) prints for the same call; the runner compares both the
//! printed lines and the resulting trees. Paths in args are relative to <root>.
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use tally_integrations::ops::pass_over_files::removal_pass;
use tally_integrations::ops::settings_hooks::{may_carry, remove, remove_prompt_every_name, ErrorKind, HookSpec};
use tally_integrations::ops::status_line;

fn kind(e: ErrorKind) -> &'static str {
    match e {
        ErrorKind::Unreadable => "unreadable",
        ErrorKind::Encoding => "encoding",
        ErrorKind::Unsupported => "unsupported",
        ErrorKind::Io { .. } => "io",
        ErrorKind::Incomplete => "incomplete",
    }
}

pub fn run(args: &[String]) -> ExitCode {
    let [root, op, rest @ ..] = args else { return ExitCode::from(2) };
    let at = |rel: &str| Path::new(root).join(rel);
    // The Swift functions that return Void print a bare "ok"; the ones that return Bool say whether the file changed.
    let line = |r: Result<bool, ErrorKind>, with_changed: bool| match r {
        Ok(c) if with_changed => println!("ok changed={c}"),
        Ok(_) => println!("ok"),
        Err(e) => println!("err:{}", kind(e)),
    };
    let spec = |name: &str| match name {
        "agent" => Some(HookSpec::Agent),
        "knock" => Some(HookSpec::Knock),
        "notification" => Some(HookSpec::Notification),
        "artifact" => Some(HookSpec::ArtifactRetired),
        _ => None,
    };
    match (op.as_str(), rest) {
        ("prompt", [f]) => line(remove(&at(f), HookSpec::Prompt { matcher: None }), true),
        ("prompt-matcher", [f, m]) => line(remove(&at(f), HookSpec::Prompt { matcher: Some(m) }), true),
        ("prompt-every", [f]) => line(remove_prompt_every_name(&at(f)), true),
        ("statusline", [f, command]) => line(status_line::remove(&at(f), command), true),
        (name, [f]) if spec(name).is_some() => line(remove(&at(f), spec(name).unwrap()), name == "notification"),
        (from, files) if from.starts_with("from-") && spec(&from[5..]).is_some() => {
            let s = spec(&from[5..]).unwrap();
            let files: Vec<PathBuf> = files.iter().map(|f| at(f)).collect();
            let pass = removal_pass(&files, &|f| may_carry(f, s), &|f| remove(f, s).map(|_| ()), ErrorKind::Incomplete);
            println!("remembered={} failure={}", crate::remembered(&pass.remembered, root), pass.failure.map_or("nil", kind));
        }
        _ => return ExitCode::from(2),
    }
    ExitCode::SUCCESS
}
