use tally_session_send::permit::WriteState;
use tally_session_send::result::{after_write, receipt, refused, sent, waited, CandidateInfo, Completion, ErrorInfo, ErrorKind, Receipt, TargetInfo, Written};

fn candidates() -> Vec<CandidateInfo> {
    ["t7", "t8"]
        .iter()
        .map(|a| CandidateInfo {
            address: Some((*a).into()),
            provider: Some("claude".into()),
            directory: Some("/work/repo".into()),
            state: Some("idle".into()),
            supervisor_pid: Some(1),
        })
        .collect()
}

#[test]
fn an_ambiguous_refusal_lists_the_addresses_and_sent_nothing() {
    let doc = refused(ErrorKind::AmbiguousTarget, "two windows".into(), "type", candidates(), None);
    let v: serde_json::Value = serde_json::from_str(&doc.to_json()).unwrap();
    assert_eq!(v["schemaVersion"], 1);
    assert_eq!(v["error"]["kind"], "ambiguous_target");
    assert_eq!(v["error"]["candidates"][0]["address"], "t7");
    assert_eq!(v["error"]["candidates"][1]["address"], "t8");
    assert_eq!(v["transport"]["state"], "not_sent");
    assert_eq!(v["receipt"]["state"], "none");
    assert_eq!(v["completion"]["state"], "not_requested");
    assert!(v["completion"]["turnId"].is_null());
}

#[test]
fn exit_codes_tell_ambiguous_from_not_found_and_keep_the_old_ones() {
    assert_eq!(ErrorKind::NotFound.exit_code(), 3);
    assert_eq!(ErrorKind::Asleep.exit_code(), 3);
    assert_eq!(ErrorKind::Usage.exit_code(), 2);
    assert_eq!(ErrorKind::AmbiguousTarget.exit_code(), 8);
    assert_eq!(ErrorKind::StaleTarget.exit_code(), 4);
    assert_eq!((ErrorKind::DialogOpen.exit_code(), ErrorKind::DialogOpen.as_str()), (6, "dialog_open"));
    let kinds = [
        ErrorKind::NotFound,
        ErrorKind::AmbiguousTarget,
        ErrorKind::ProviderMismatch,
        ErrorKind::Asleep,
        ErrorKind::StaleTarget,
        ErrorKind::UnsupportedTransport,
        ErrorKind::TargetUnavailable,
        ErrorKind::TargetBusy,
        ErrorKind::DialogOpen,
        ErrorKind::Usage,
    ];
    let names: std::collections::HashSet<_> = kinds.iter().map(|k| k.as_str()).collect();
    assert_eq!(names.len(), kinds.len());
}

#[test]
fn only_a_codex_native_prompt_is_a_receipt() {
    assert_eq!(receipt("codex", true).state, "received");
    assert_eq!(receipt("codex", false).state, "unconfirmed");
    // A Claude paste plus Return, however it ended, is never a receipt.
    assert_eq!(receipt("claude", true).state, "unconfirmed");
}

#[test]
fn a_sent_document_carries_the_target_binding_and_a_fresh_request_id() {
    let target = TargetInfo::local(Some("t7".into()), Some("claude".into()), Some("b".into()));
    let a = sent(Some(target.clone()), "type", "queued", receipt("claude", false));
    let b = sent(Some(target), "type", "queued", receipt("claude", false));
    assert_ne!(a.request_id, b.request_id);
    let v: serde_json::Value = serde_json::from_str(&a.to_json()).unwrap();
    assert_eq!(v["target"]["bindingId"], "b");
    assert_eq!(v["target"]["scope"], "local");
    assert!(v["error"].is_null());
    assert_eq!(v["receipt"]["state"], "unconfirmed");
}

fn written_doc(written: Written, state: &str, receipt_in: tally_session_send::result::Receipt, error: Option<ErrorInfo>) -> serde_json::Value {
    let target = TargetInfo::local(Some("t7".into()), Some("claude".into()), Some("b".into()));
    serde_json::from_str(&after_write(Some(target), "type", state, written, receipt_in, error).to_json()).unwrap()
}

#[test]
fn only_a_write_known_to_have_left_nothing_reads_as_not_sent() {
    let why = || Some(ErrorInfo { kind: "target_unavailable", message: "the terminal refused the rest".into(), candidates: vec![] });
    // (written, transport state the caller gives, expected transport.state, expected transport.written, expected receipt)
    for (written, given, state, word, receipt_state) in [
        (Written::Known(WriteState::Nothing), "failed-tty", "not_sent", "nothing", "none"),
        (Written::Known(WriteState::Partial), "failed-tty", "failed-tty", "partial", "unconfirmed"),
        (Written::Known(WriteState::Partial), "not_sent", "unconfirmed", "partial", "unconfirmed"),
        (Written::Known(WriteState::Whole), "unconfirmed-input", "unconfirmed-input", "whole", "unconfirmed"),
        (Written::Unknown, "failed-tty", "unconfirmed", "unknown", "unconfirmed"),
        (Written::Unknown, "not_sent", "unconfirmed", "unknown", "unconfirmed"),
    ] {
        let v = written_doc(written, given, receipt("claude", false), why());
        assert_eq!(v["transport"]["state"], state, "{written:?} {given}");
        assert_eq!(v["transport"]["written"], word, "{written:?} {given}");
        assert_eq!(v["receipt"]["state"], receipt_state, "{written:?} {given}");
        assert_eq!(v["error"]["message"], "the terminal refused the rest", "error rides beside the transport, {written:?}");
        assert_eq!(v["schemaVersion"], 1);
    }
    // A whole send keeps a real receipt; a partial or unknown one cannot claim it.
    assert_eq!(written_doc(Written::Known(WriteState::Whole), "typed", receipt("codex", true), None)["receipt"]["state"], "received");
    assert_eq!(written_doc(Written::Known(WriteState::Partial), "typed", receipt("codex", true), None)["receipt"]["state"], "unconfirmed");
    assert_eq!(written_doc(Written::Unknown, "typed", receipt("codex", true), None)["receipt"]["state"], "unconfirmed");
}

#[test]
fn a_refusal_says_nothing_was_written_and_the_old_sent_constructor_says_it_does_not_know() {
    let v: serde_json::Value = serde_json::from_str(&refused(ErrorKind::NotFound, "no window".into(), "type", vec![], None).to_json()).unwrap();
    assert_eq!((v["transport"]["state"].as_str(), v["transport"]["written"].as_str()), (Some("not_sent"), Some("nothing")));
    let v: serde_json::Value = serde_json::from_str(&sent(None, "type", "queued", receipt("claude", false)).to_json()).unwrap();
    assert_eq!((v["transport"]["state"].as_str(), v["transport"]["written"].as_str()), (Some("queued"), Some("unknown")));
}

fn waited_doc(state: &str, written: Written, receipt_in: Receipt) -> serde_json::Value {
    serde_json::from_str(&waited(None, "type", state, written, receipt_in, Completion::not_requested()).to_json()).unwrap()
}

/// Expected cells come from the table in the pack plan, written out by hand.
#[test]
fn waited_reports_written_and_never_withdraws_a_possible_write() {
    let none = || Receipt { state: "none", evidence: None };
    let w = |s| Written::Known(s);
    // (state given, written, receipt given, expected state, expected written, expected receipt state, expected evidence)
    for (given, written, rec, state, word, rstate, evidence) in [
        ("withdrawn", w(WriteState::Nothing), receipt("claude", false), "withdrawn", "nothing", "none", None),
        ("not_sent", w(WriteState::Nothing), receipt("codex", true), "not_sent", "nothing", "none", None),
        ("withdrawn", w(WriteState::Whole), none(), "unconfirmed", "whole", "unconfirmed", None),
        ("not_sent", w(WriteState::Whole), none(), "unconfirmed", "whole", "unconfirmed", None),
        ("withdrawn", w(WriteState::Partial), none(), "unconfirmed", "partial", "unconfirmed", None),
        ("not_sent", w(WriteState::Partial), none(), "unconfirmed", "partial", "unconfirmed", None),
        ("withdrawn", Written::Unknown, none(), "unconfirmed", "unknown", "unconfirmed", None),
        ("not_sent", Written::Unknown, none(), "unconfirmed", "unknown", "unconfirmed", None),
        ("submitted", w(WriteState::Whole), receipt("claude", false), "submitted", "whole", "unconfirmed", None),
        ("submitted", w(WriteState::Whole), receipt("codex", true), "submitted", "whole", "received", Some("codex_native_prompt")),
        ("moved-account", w(WriteState::Nothing), receipt("claude", false), "moved-account", "nothing", "unconfirmed", None),
        ("failed-tty", w(WriteState::Partial), receipt("codex", true), "failed-tty", "partial", "unconfirmed", None),
        ("submitted", Written::Unknown, receipt("codex", true), "submitted", "unknown", "unconfirmed", None),
    ] {
        let v = waited_doc(given, written, rec);
        let ctx = format!("{given} {written:?}");
        assert_eq!(v["transport"]["state"], state, "{ctx}");
        assert_eq!(v["transport"]["written"], word, "{ctx}");
        assert_eq!(v["receipt"]["state"], rstate, "{ctx}");
        assert_eq!(v["receipt"]["evidence"].as_str(), evidence, "{ctx}");
    }
}

#[test]
fn supervisor_written_prefers_the_explicit_value_and_reads_legacy_answers() {
    let w = Written::from_supervisor;
    let (nothing, partial, whole) = (Written::Known(WriteState::Nothing), Written::Known(WriteState::Partial), Written::Known(WriteState::Whole));
    // An explicit word wins over what the outcome would say, and a word this build does not know is unknown.
    assert_eq!(w("refused-expired", Some("partial"), None), partial);
    assert_eq!(w("submitted", Some("nothing"), None), nothing);
    assert_eq!(w("failed-tty", Some("whole"), Some(true)), whole);
    assert_eq!(w("refused-expired", Some("some-later-word"), None), Written::Unknown);
    // An answer from before `written`: only the outcomes decided before the first key are nothing.
    assert_eq!(w("refused-expired", None, None), nothing);
    assert_eq!(w("refused-not-reporting", None, Some(false)), nothing);
    assert_eq!(w("moved-account", None, None), nothing);
    assert_eq!(w("reopened-provider", None, None), nothing);
    assert_eq!(w("submitted", None, None), whole);
    assert_eq!(w("model-set", None, None), whole);
    assert_eq!(w("failed-tty", None, Some(true)), partial);
    assert_eq!(w("failed-tty", None, None), Written::Unknown);
    for walked in ["unconfirmed-input", "refused-model-screen", "refused-model-missing", "model-saved-default", "a-later-outcome"] {
        assert_eq!(w(walked, None, None), Written::Unknown, "{walked}");
    }
    // A refusal that claims nothing was written while the old flag says a byte went out cannot be nothing.
    assert_eq!(w("refused-expired", None, Some(true)), Written::Unknown);
}

#[test]
fn a_document_uses_its_pin_id_when_present() {
    let pinned = sent(None, "type", "queued", receipt("claude", false)).with_request_id(Some("pin-123".into()));
    assert_eq!(pinned.request_id, "pin-123");
    let (a, b) = (sent(None, "type", "queued", receipt("claude", false)), sent(None, "type", "queued", receipt("claude", false)).with_request_id(None));
    assert_ne!(a.request_id, b.request_id);
    assert!(a.request_id.len() == 36 && a.request_id.matches('-').count() == 4, "{}", a.request_id);
    let v: serde_json::Value = serde_json::from_str(&refused(ErrorKind::Usage, "x".into(), "type", vec![], None).with_request_id(Some("pin-9".into())).to_json()).unwrap();
    assert_eq!(v["requestId"], "pin-9");
}
