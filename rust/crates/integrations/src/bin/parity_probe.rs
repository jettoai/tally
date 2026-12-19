//! The Rust side of tests/run-rmparity-tests.sh.
//!  * `parity_probe claudejson <original> <target> <out>` writes what `render` produces for the
//!    target object laid out like the original file.
//!  * `parity_probe foundation <A|B|C> <value> <out>` writes the value the way the app writes its
//!    own JSON files (see json::foundation for the three styles).
//! Exit 7 means the value could not be written (the Swift oracle uses the same code).
// The removal modes need ops and receipt, which are Unix-only; elsewhere they exit 2 like bad usage.
#[cfg(unix)]
#[path = "parity_probe/settings.rs"]
mod settings;
#[cfg(not(unix))]
mod settings {
    pub fn run(_: &[String]) -> std::process::ExitCode {
        std::process::ExitCode::from(2)
    }
}
use std::process::ExitCode;
use tally_integrations::json::foundation::{write, Style};
use tally_integrations::json::{layout::render, scan::parse, value::Json};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("--version") {
        // Proof of which mutation switches this binary was built with.
        println!(
            "parity_probe mutant-serde={} mutant-array={} mutant-noverify={} mutant-ordinal={} mutant-display={} mutant-dropunknown={}",
            cfg!(feature = "mutant-serde"),
            cfg!(feature = "mutant-array"),
            cfg!(feature = "mutant-noverify"),
            cfg!(feature = "mutant-ordinal"),
            cfg!(feature = "mutant-display"),
            cfg!(feature = "mutant-dropunknown")
        );
        println!(
            "parity_probe settings: mutant-keepempty={} mutant-dropentry={} mutant-symlink={}",
            cfg!(feature = "mutant-keepempty"),
            cfg!(feature = "mutant-dropentry"),
            cfg!(feature = "mutant-symlink")
        );
        println!(
            "parity_probe files-mutants halfopen={} foreign-shim={} keep-folder={}",
            cfg!(feature = "mutant-halfopen"),
            cfg!(feature = "mutant-foreign-shim"),
            cfg!(feature = "mutant-keep-folder")
        );
        println!(
            "parity_probe ops6 mutant-fingerprint={} mutant-hashguard={} mutant-loosegroup={}",
            cfg!(feature = "mutant-fingerprint"),
            cfg!(feature = "mutant-hashguard"),
            cfg!(feature = "mutant-loosegroup")
        );
        return ExitCode::SUCCESS;
    }
    if args.get(1).map(String::as_str) == Some("ops6") {
        return ops6(&args[2..]);
    }
    if args.get(1).map(String::as_str) == Some("manifest") {
        return manifest(&args[2..]);
    }
    if args.get(1).map(String::as_str) == Some("settings") {
        return settings::run(&args[2..]);
    }
    if args.get(1).map(String::as_str) == Some("files") {
        return files(&args[2..]);
    }
    let [_, mode, first, second, third] = args.as_slice() else {
        eprintln!("usage: parity_probe claudejson <original> <target> <out> | foundation <A|B|C> <value> <out> | manifest <existing|-> <component> <now> <version> <out> <set|nil> [path ...]");
        return ExitCode::from(2);
    };
    let object = |path: &str| {
        std::fs::read(path).ok().and_then(|b| parse(&b)).map(|p| p.value).filter(|v| matches!(v, Json::Object(_)))
    };
    let result = match mode.as_str() {
        "claudejson" => {
            // A missing original is a file that does not exist yet.
            let original = std::fs::read(first).ok();
            let Some(target) = object(second) else { return ExitCode::from(2) };
            render(&target, original.as_deref()).map_err(|_| ())
        }
        "foundation" => {
            let style = match first.as_str() {
                "A" => Style::PrettySerialization,
                "B" => Style::CompactSerialization,
                "C" => Style::PrettyEncoder,
                _ => return ExitCode::from(2),
            };
            let Some(value) = object(second) else { return ExitCode::from(2) };
            write(&value, style).map_err(|_| ())
        }
        _ => return ExitCode::from(2),
    };
    match result {
        Ok(bytes) => match std::fs::write(third, bytes) {
            Ok(()) => ExitCode::SUCCESS,
            Err(_) => ExitCode::from(2),
        },
        Err(()) => ExitCode::from(7),
    }
}

#[cfg(unix)]
/// `manifest <existing|-> <component> <now> <version> <out> <set|nil> [path ...]`: what the Rust
/// projector primitive writes for the same edit the Swift oracle applies through `writeManifest`.
fn manifest(args: &[String]) -> ExitCode {
    let [existing, component, now, version, out, mode, paths @ ..] = args else { return ExitCode::from(2) };
    let (Ok(now), true) = (now.parse::<i64>(), mode == "set" || mode == "nil") else { return ExitCode::from(2) };
    let existing = (existing != "-").then(|| std::fs::read(existing).ok()).flatten();
    let paths = (mode == "set").then_some(paths);
    match tally_integrations::receipt::legacy::write_manifest(existing.as_deref(), component, paths, now, version) {
        Ok(bytes) => match std::fs::write(out, bytes) {
            Ok(()) => ExitCode::SUCCESS,
            Err(_) => ExitCode::from(2),
        },
        Err(_) => ExitCode::from(7),
    }
}

#[cfg(unix)]
/// `files <root> <ops-file>`: the removal operations of package 5 against a tree, one result line
/// per op in the vocabulary of tests/rmparity/files/main.swift.
fn files(args: &[String]) -> ExitCode {
    use std::path::{Path, PathBuf};
    use tally_integrations::ops::owned_files::{ErrorKind, OpError};
    use tally_integrations::ops::{cli_link, completion, prompt_commands, shim_zshenv, skill_files};
    let [root, script] = args else { return ExitCode::from(2) };
    let Ok(script) = std::fs::read_to_string(script) else { return ExitCode::from(2) };
    let class = |e: &OpError| match e.kind {
        ErrorKind::Unreadable => "Unreadable",
        ErrorKind::HalfOpenBlock => "HalfOpenBlock",
        ErrorKind::Io => "Io",
    };
    let verdict = |r: Result<bool, OpError>| match r {
        Ok(b) => format!("ok {b}"),
        Err(e) => format!("err {}", class(&e)),
    };
    // The pass ops print what `removalPass` returns: the receipt's paths (relative to the tree) and the failure class.
    let pass_line = |p: &tally_integrations::ops::pass_over_files::Pass<OpError>, root: &str| {
        format!("ok remembered={} failure={}", remembered(&p.remembered, root), p.failure.as_ref().map_or("nil", class))
    };
    // Swift's `throws -> Void` prints a bare `ok`.
    let done = |r: Result<(), OpError>| verdict(r.map(|_| true)).replace("ok true", "ok");
    for (n, line) in script.lines().enumerate() {
        let words: Vec<&str> = line.split(' ').collect();
        let paths: Vec<PathBuf> = words[1..].iter().map(|w| Path::new(root).join(w)).collect();
        let former = tally_integrations::receipt::legacy::FORMER_NAMES;
        let result = match (words[0], paths.as_slice()) {
            ("cli-link", [p]) => verdict(cli_link::remove(p)),
            ("completion", [p]) => verdict(completion::remove_file(p)),
            ("prompt-command", [p]) => done(prompt_commands::remove_file(p)),
            ("prompt-every-name", [p]) => done(prompt_commands::remove_every_name(p, &former)),
            ("strip-block", [p]) => done(shim_zshenv::strip_block(p)),
            ("skill-file", [p]) => done(skill_files::remove_file(p).map(|_| ())),
            ("skill-files", ps) => done(skill_files::remove_files(ps)),
            ("pass-completion", ps) => pass_line(&completion::remove_pass(ps), root),
            ("pass-skill", ps) => pass_line(&skill_files::remove_pass(ps), root),
            ("pass-command", ps) => pass_line(&prompt_commands::remove_pass(ps, &former), root),
            ("clear-former", [p]) => verdict(skill_files::clear_former(p)),
            ("shim", [bin, zshenv, _]) => done(shim_zshenv::remove_shim(bin, zshenv, words[3])),
            _ => return ExitCode::from(2),
        };
        println!("{} {} => {result}", n + 1, line);
    }
    ExitCode::SUCCESS
}

/// A pass's receipt as both oracles print it: paths relative to the tree, comma separated, or nil.
#[cfg(unix)]
fn remembered(paths: &Option<Vec<String>>, root: &str) -> String {
    paths.as_ref().map_or("nil".to_string(), |r| {
        r.iter().map(|p| p.strip_prefix(&format!("{root}/")).unwrap_or(p).to_string()).collect::<Vec<_>>().join(",")
    })
}

#[cfg(unix)]
/// `ops6 mcp <file> <perturb> <result>` | `ops6 codex <root> <result>` | `ops6 harness <root> <result>`:
/// runs one removal (the Swift oracle in tests/rmparity/ops6 runs the real function on the same
/// tree) and writes the outcome class to <result>. `perturb` N appends a newline to the file
/// during each of the first N reads, as a concurrent writer would.
fn ops6(args: &[String]) -> ExitCode {
    use tally_integrations::ops::{claude_state, codex_hooks, harness_tools};
    let outcome = match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["mcp", file, perturb, _] => {
            let path = std::path::Path::new(file);
            let n: usize = perturb.parse().unwrap_or(0);
            let result = if n == 0 {
                claude_state::remove_mcp_server(path)
            } else {
                let mut seen = 0;
                claude_state::edit_claude_state(path, 3, |state| {
                    seen += 1;
                    let edited = claude_state::state_without_mcp_server(state);
                    if seen <= n {
                        use std::io::Write;
                        let _ = std::fs::OpenOptions::new().append(true).open(path).and_then(|mut f| f.write_all(b"\n"));
                    }
                    edited
                })
            };
            match result {
                Ok(changed) => format!("ok:{changed}"),
                Err(claude_state::Error::Unreadable) => "unreadable".into(),
                Err(_) => "foundation-error".into(),
            }
        }
        ["codex", root, _] => match codex_hooks::remove(std::path::Path::new(root)) {
            Ok(()) => "ok".into(),
            Err(codex_hooks::Error::InvalidDocument) => "invalid-document".into(),
            Err(codex_hooks::Error::InvalidHooksObject) => "invalid-hooks-object".into(),
            Err(codex_hooks::Error::InvalidEventRemovalPending) => "invalid-event-removal-pending".into(),
            Err(codex_hooks::Error::CannotLock) => "cannot-lock".into(),
            Err(_) => "foundation-error".into(),
        },
        ["harness", root, _] => match harness_tools::remove(root) {
            Ok(()) => "ok".into(),
            Err(e) => e.name(),
        },
        ["replace", path, expected, replacement, _] => {
            let contents = |p: &str| (p != "-").then(|| std::fs::read(p).ok()).flatten();
            let (expected, replacement) = (contents(expected), contents(replacement));
            match tally_integrations::ops::harness_io::replace(path, expected.as_deref(), replacement.as_deref()) {
                Ok(()) => "ok".into(),
                Err(e) => tally_integrations::ops::harness_tools::Error::Io(e).name(),
            }
        }
        _ => return ExitCode::from(2),
    };
    match std::fs::write(args.last().expect("matched above"), outcome) {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::from(2),
    }
}

#[cfg(not(unix))]
fn manifest(_: &[String]) -> ExitCode {
    ExitCode::from(2)
}

#[cfg(not(unix))]
fn files(_: &[String]) -> ExitCode {
    ExitCode::from(2)
}

#[cfg(not(unix))]
fn ops6(_: &[String]) -> ExitCode {
    ExitCode::from(2)
}
