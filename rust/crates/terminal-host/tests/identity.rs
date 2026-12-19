//! Which evidence may name a conversation that is then acted on, act by act. Written out cell by
//! cell from the evidence table of the switch design (argv names the expected history only; a
//! request and a proven fork are vouched but start no chain; the status line is the one witness for
//! every act); a time, however it is measured, is never one, and a word nobody knows names nothing.

use tally_terminal_host::identity::permits;

const ACTS: [&str; 6] = ["carry", "pin", "publish", "send", "joinkey", "cap"];

#[test]
fn each_witness_vouches_for_exactly_its_acts() {
    // (evidence, [carry, pin, publish, send, joinkey, cap])
    for (evidence, allowed) in [
        ("argv", [true, true, false, false, true, true]),
        ("request", [true, true, true, true, false, true]),
        ("fork", [true, true, true, true, false, true]),
        ("statusline", [true, true, true, true, true, true]),
        ("session_start", [true, true, true, true, true, true]),
    ] {
        for (act, want) in ACTS.iter().zip(allowed) {
            assert_eq!(permits(evidence, act), want, "{evidence} for {act}");
        }
    }
}

#[test]
fn a_time_or_an_unknown_word_vouches_for_nothing() {
    for evidence in ["mtime", "birth", "candidate", "conflict", "born_after_launch", "pid_slot", "directory_pointer", "", "Statusline", "pinned"] {
        for act in ACTS {
            assert!(!permits(evidence, act), "{evidence:?} for {act}");
        }
    }
    assert!(!permits("statusline", "an act nobody listed"));
}

use tally_terminal_host::identity::{decide, Facts, Resume};

#[test]
fn the_decision_has_four_answers_and_wait_is_the_default() {
    let base = Facts::default();
    // (what is known, the answer): expectations are the four outcomes of the c11 ruling, row by row
    let rows = [
        (base, Resume::Wait),                                                                        // nothing known
        (Facts { fresh: true, ..base }, Resume::Fresh),                                              // explicit empty window
        (Facts { carry_vouched: true, file_readable: true, ..base }, Resume::Carry),                  // vouched and readable
        (Facts { carry_vouched: true, ..base }, Resume::Wait),                                       // vouched, file missing
        (Facts { file_readable: true, ..base }, Resume::Wait),                                       // a file nobody vouched for
        (Facts { flags_keep_conversation: true, ..base }, Resume::Carry),                             // same account, --continue/--resume id
        (Facts { picker_launch: true, picker_untouched: true, ..base }, Resume::ReopenPicker),        // menu still open
        (Facts { picker_launch: true, ..base }, Resume::Wait),                                       // someone typed: maybe chosen, maybe not
        (Facts { picker_launch: true, picker_untouched: true, file_readable: true, ..base }, Resume::ReopenPicker), // a sibling's file changes nothing
        (Facts { picker_launch: true, picker_untouched: true, carry_vouched: true, file_readable: true, ..base }, Resume::Carry),
        (Facts { picker_launch: true, flags_keep_conversation: true, ..base }, Resume::Wait),        // a bare --resume names nobody
        (Facts { fresh: true, picker_launch: true, ..base }, Resume::Fresh),
        // a window that may have moved conversations: nothing carries, whatever else says yes
        (Facts { identity_blocked: true, ..base }, Resume::Wait),
        (Facts { identity_blocked: true, carry_vouched: true, file_readable: true, ..base }, Resume::Wait),
        (Facts { identity_blocked: true, flags_keep_conversation: true, ..base }, Resume::Wait),
        (Facts { identity_blocked: true, picker_launch: true, picker_untouched: true, ..base }, Resume::Wait),
        (Facts { identity_blocked: true, fresh: true, ..base }, Resume::Fresh), // an explicit empty window needs no identity
    ];
    for (facts, want) in rows {
        assert_eq!(decide(facts), want, "{facts:?}");
    }
}
