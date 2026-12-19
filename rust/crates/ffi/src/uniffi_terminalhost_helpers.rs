//! The non-exported helpers of the terminal-host FFI surface (uniffi_terminalhost.rs): how a herdr
//! read becomes a `FfiHerdrAnswer`, and how `tally read` resolves its address. Split out when that
//! file went past 500 lines. The records and every `#[uniffi::export]` function stay there, because
//! moving either to another module changes the API checksum and so the generated bindings.
use crate::uniffi_terminalhost::FfiHerdrAnswer;
use std::path::Path;
use tally_session_send as ss;
use tally_terminal_host as th;

pub(crate) fn answer(r: Result<String, th::herdr_core::Fail>) -> FfiHerdrAnswer {
    match r {
        Ok(text) => FfiHerdrAnswer { status: "ok".into(), text },
        Err(th::herdr_core::Fail::Gone(why)) => FfiHerdrAnswer { status: "gone".into(), text: why },
        Err(f) => FfiHerdrAnswer { status: "failed".into(), text: f.why() },
    }
}

// A read the core marked `complete:false` answers `partial`, with the text it gave: a menu on it is
// still a menu (SessionScreenMenu.swift), and nothing else may be read off it. Said here and not on
// the record above, whose doc comment the generated Swift copies (scripts/gen-uniffi.sh --check).
pub(crate) fn read_answer(r: Result<th::herdr_core::Screen, th::herdr_core::Fail>) -> FfiHerdrAnswer {
    match r {
        Ok(th::herdr_core::Screen::Whole(text)) => answer(Ok(text)),
        Ok(th::herdr_core::Screen::Partial(text)) => FfiHerdrAnswer { status: "partial".into(), text },
        Err(f) => answer(Err(f)),
    }
}

/// What `tally read` and `tally wait-text` make of `--target`: the window the roster names, chosen once by
/// `session-send::resolve` (a look needs no pin and may be at a lone sleeping window), or the refusal.
/// A host check is the terminal-host crate's, made on the supervisor key this hands over.
pub(crate) fn observe_resolution(rows: &[ss::resolve::Candidate], address: &str, state_dir: &Path) -> th::observe::Resolution {
    use ss::resolve::{Kind, Op, ResolveRefusal, Selector};
    use ss::result::ErrorKind;
    let refuse = |kind: ErrorKind, message: String| th::observe::Resolution {
        supervisor_pid: 0,
        supervisor_start: String::new(),
        refusal: Some(th::observe::Refusal { state: kind.as_str().to_string(), exit_code: kind.exit_code(), message }),
    };
    match ss::resolve::resolve(rows, Selector::Target(address), None, Op::Observe, state_dir) {
        Ok(w) => {
            let key = w.supervisor_key();
            th::observe::Resolution { supervisor_pid: key.pid, supervisor_start: key.start, refusal: None }
        }
        Err(ResolveRefusal::NoMatch(o)) => match o.kind {
            Kind::NotFound | Kind::NoneOfProvider => refuse(
                ErrorKind::NotFound,
                format!(
                    "no supervised window has the address {address}. `tally status --json` lists every window with its \
                     address under sessions[].address; an address belongs to one window and is not reused after it closes"
                ),
            ),
            Kind::Ambiguous => refuse(
                ErrorKind::AmbiguousTarget,
                format!("more than one window holds the address {address}, which should not happen; nothing was read"),
            ),
            _ => refuse(ErrorKind::TargetUnavailable, format!("the window at {address} publishes no supervisor to read through")),
        },
        Err(ResolveRefusal::Stale(what, _)) => {
            refuse(ErrorKind::StaleTarget, format!("the window at {address} changed since it was listed ({what}), so nothing was read from it"))
        }
        Err(ResolveRefusal::Unsupported(_)) => {
            refuse(ErrorKind::StaleTarget, format!("the window at {address} is no longer running"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use th::herdr_core::{Fail, Screen};

    fn said(r: Result<Screen, Fail>) -> (String, String) {
        let a = read_answer(r);
        (a.status, a.text)
    }

    #[test]
    fn a_read_the_core_marked_partial_answers_partial_with_its_text() {
        assert_eq!(said(Ok(Screen::Partial("p".into()))), ("partial".into(), "p".into()));
        assert_eq!(said(Ok(Screen::Whole("w".into()))), ("ok".into(), "w".into()));
        assert_eq!(said(Err(Fail::Gone("g".into()))), ("gone".into(), "g".into()));
        let refused = Fail::Refused { kind: "protocol".into(), message: "m".into() };
        assert_eq!(said(Err(refused)).0, "failed");
    }
}
