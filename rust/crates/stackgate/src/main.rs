//! tally-stackgate check BINARY | population REPO_ROOT | notes-* (release notes helpers, see relnotes.rs)
//!
//!     check BINARY            gate every function in TARGETS (BINARY: thin arm64 or universal)
//!     population REPO_ROOT    reconcile TARGETS and EXCLUDED with the sleeping/polling loops found in
//!                             TallyCLI/ (the census that built the table)
//!     release-snapshot ROOT TAG SOURCE BASE
//!                             the public repo's one commit for this release (snapshot.rs); prints its sha
//!
//! Exit: 0 all green, 1 at least one red or the gate itself could not run (missing tool, bad input), 2 usage.
use std::process::ExitCode;
use tally_stackgate::{binary, population, relnotes, snapshot};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut out = std::io::stdout().lock();
    let result = match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["check", bin] => binary::check(bin, &mut out),
        ["population", root] => population::population(root, &mut out),
        ["release-snapshot", root, tag, source, base] => snapshot::release_snapshot(root, tag, source, base).map(|sha| println!("{sha}")).map(|()| 0),
        [first, ..] if first.starts_with("notes-") => {
            return match relnotes::dispatch(&args.iter().map(String::as_str).collect::<Vec<_>>()) {
                Ok(()) => ExitCode::SUCCESS,
                Err((msg, rc)) => {
                    eprintln!("{first}: {msg}");
                    ExitCode::from(rc)
                }
            };
        }
        _ => {
            eprintln!("usage: tally-stackgate check BINARY | population REPO_ROOT | release-snapshot ROOT TAG SOURCE BASE | notes-base|notes-target|notes-ledger|notes-merge|notes-unseen|notes-appcast ...");
            return ExitCode::from(2);
        }
    };
    match result {
        Ok(0) => ExitCode::SUCCESS,
        Ok(_) => ExitCode::from(1),
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(1)
        }
    }
}
