//! The gate's own tests. Expected values are written out by hand from the loop shapes below (and from the
//! original Python self-test), not computed by the code under test.
use crate::asm::{imm, loop_heads, parse_line, trailing_hex};
use crate::binary::{check, gate_asm, key_of, resolve};
use crate::population::{census_files, reconcile, EXCLUDED, TARGETS};
use crate::spflow::{analyze, head_verdict};
use std::collections::BTreeSet;

const HEAD: u64 = 0x100000004;
const PRE: &str = "100000000: stp x29, x30, [sp, #-16]!";

fn verdict(body: &[&str]) -> Vec<String> {
    let text = format!("{PRE}\n{}\n", body.join("\n"));
    head_verdict(&analyze(&text, HEAD))
}

fn backedges(body: &[&str]) -> usize {
    analyze(&format!("{PRE}\n{}\n", body.join("\n")), HEAD).unwrap().backedges
}

// One dynamic stack slot per pass (chkstk-style `sub` of a run-time size), then back to the head.
const LEAK: [&str; 6] = ["100000004: nop", "100000008: sub x8, sp, x9", "10000000c: mov sp, x8", "100000010: cbz x0, 0x100000018",
    "100000014: b 0x100000004", "100000018: ret"];
// The same slot, given back before the back edge (what a stacksave/stackrestore pair does).
const BALANCED: [&str; 8] = ["100000004: nop", "100000008: mov x20, sp", "10000000c: sub x8, sp, x9", "100000010: mov sp, x8",
    "100000014: mov sp, x20", "100000018: cbz x0, 0x100000020", "10000001c: b 0x100000004", "100000020: ret"];
// Two paths reach one join with different sp.
const JOIN: [&str; 7] = ["100000004: nop", "100000008: cbz x0, 0x100000014", "10000000c: sub x8, sp, x9", "100000010: mov sp, x8",
    "100000014: cbz x1, 0x10000001c", "100000018: b 0x100000004", "10000001c: ret"];
// A jump table in the loop: the interpreter can not follow it.
const INDIRECT: [&str; 3] = ["100000004: nop", "100000008: br x8", "10000000c: b 0x100000004"];
// sp set from a register the interpreter knows nothing about.
const UNKNOWN_SP: [&str; 6] = ["100000004: nop", "100000008: ldr x8, [x1]", "10000000c: mov sp, x8", "100000010: cbz x0, 0x100000018",
    "100000014: b 0x100000004", "100000018: ret"];
// sp saved in an x29 slot, a call clears the caller-saved registers, the slot gives it back.
const SPILL: [&str; 11] = ["100000004: nop", "100000008: mov x9, sp", "10000000c: str x9, [x29, #-8]", "100000010: sub x8, sp, x10",
    "100000014: mov sp, x8", "100000018: bl 0x100000100", "10000001c: ldr x9, [x29, #-8]", "100000020: mov sp, x9",
    "100000024: cbz x0, 0x10000002c", "100000028: b 0x100000004", "10000002c: ret"];

#[test]
fn balanced_loop_is_green() {
    assert_eq!(verdict(&BALANCED), Vec::<String>::new());
    assert_eq!(backedges(&BALANCED), 1); // green because the back edge was reached and balanced, not because nothing ran
}

#[test]
fn one_leaked_slot_per_pass_is_red() {
    assert_eq!(verdict(&LEAK), ["1 back edge(s) return with sp moved"]);
}

#[test]
fn a_join_with_different_sp_is_red() {
    assert_eq!(verdict(&JOIN), ["1 join(s) with different sp"]);
}

#[test]
fn an_indirect_branch_is_red() {
    assert_eq!(verdict(&INDIRECT), ["1 indirect branch(es)"]);
}

#[test]
fn sp_from_an_unknown_value_is_red() {
    assert_eq!(verdict(&UNKNOWN_SP), ["1 back edge(s) return with sp moved", "1 sp value(s) not followed"]);
}

// sp saved in a caller-saved register, then a call: the callee may have used x9, so it is not sp any more.
const CALL_CLOBBERS: [&str; 9] = ["100000004: nop", "100000008: mov x9, sp", "10000000c: sub x8, sp, x10", "100000010: mov sp, x8",
    "100000014: bl 0x100000100", "100000018: mov sp, x9", "10000001c: cbz x0, 0x100000024", "100000020: b 0x100000004",
    "100000024: ret"];

#[test]
fn a_call_makes_a_caller_saved_register_unknown() {
    assert_eq!(verdict(&CALL_CLOBBERS), ["1 back edge(s) return with sp moved", "1 sp value(s) not followed"]);
}

#[test]
fn a_spilled_sp_reloaded_after_a_call_is_balanced() {
    assert_eq!(verdict(&SPILL), Vec::<String>::new());
    assert_eq!(backedges(&SPILL), 1);
}

const LEAK_ASM: &str = "100000000: stp x29, x30, [sp, #-16]!
100000004: nop
100000008: sub x8, sp, x9
10000000c: mov sp, x8
100000010: tbnz w1, #0x0, 0x100000004 <_f+0x4>
100000014: nop
100000018: cbz x0, 0x100000020 <_f+0x20>
10000001c: b 0x100000014 <_f+0x14>
100000020: ret
";

#[test]
fn a_leak_loop_and_a_balanced_loop_in_one_function_make_two_heads_and_only_the_first_is_red() {
    assert_eq!(loop_heads(LEAK_ASM.lines(), 0x100000000), BTreeSet::from([0x100000004, 0x100000014]));
    let (loops, red, slots) = gate_asm(LEAK_ASM, 0x100000000);
    assert_eq!(loops, 2);
    assert_eq!(
        red,
        [(0x100000004, "1 back edge(s) return with sp moved  e.g. from 0x100000010 sp= ('S0', 0, (4294967304,))".to_string())]
    );
    assert_eq!(slots, BTreeSet::from([0x100000008]));
}

#[test]
fn the_tbz_bit_number_is_not_a_branch_target() {
    let heads = loop_heads(["100000010: tbz w3, #0x1f, 0x100000004 <_f+0x4>"], 0x100000000);
    assert_eq!(heads, BTreeSet::from([0x100000004]));
}

#[test]
fn the_symbol_suffix_is_not_a_branch_target() {
    let heads = loop_heads(["100000020: b 0x100000004 <_f+0x10>"], 0x100000000);
    assert_eq!(heads, BTreeSet::from([0x100000004]));
}

#[test]
fn a_forward_branch_and_a_call_are_not_loop_heads() {
    let heads = loop_heads(["100000010: b 0x100000020", "100000014: bl 0x100000004", "100000018: b.ne 0x100000000"], 0x100000004);
    assert_eq!(heads, BTreeSet::new()); // forward; bl is not b; 0x100000000 is before the function start
}

#[test]
fn no_instruction_text_is_an_error_not_a_green_head() {
    for text in ["garbage", "", "tally:\tfile format mach-o arm64\n\nDisassembly of section __TEXT,__text:\n"] {
        assert!(analyze(text, HEAD).is_err(), "{text:?}");
        assert_eq!(head_verdict(&analyze(text, HEAD)), ["spflow produced no RESULT line"]);
    }
}

#[test]
fn objdump_lines_parse_and_headers_do_not() {
    assert_eq!(parse_line("100000004: nop"), Some((0x100000004, "nop", "")));
    assert_eq!(parse_line("   100000010: b.ne\t0x100000004 <_f+0x4>"), Some((0x100000010, "b.ne", "0x100000004 <_f+0x4>")));
    assert_eq!(parse_line("0000000100003f00 <_main>:"), None);
    assert_eq!(parse_line("tally:\tfile format mach-o arm64"), None);
    assert_eq!(parse_line("100000004:"), None);
}

#[test]
fn immediates_and_trailing_targets() {
    assert_eq!(imm("#0x10"), Some(16));
    assert_eq!(imm("#-16"), Some(-16));
    assert_eq!(imm("#0x1, lsl #16"), Some(65536));
    assert_eq!(imm("x9"), None);
    assert_eq!(imm("#0x"), None);
    assert_eq!(trailing_hex("w1, #0x0, 0x100000004"), Some(0x100000004));
    assert_eq!(trailing_hex("0x10, w3"), None);
}

#[test]
fn symbol_keys_follow_the_original_pattern_and_noise_is_skipped() {
    assert_eq!(key_of("runSupervised(args: [String]) -> Int32"), Some("runSupervised"));
    assert_eq!(key_of("specialized CodexInputRelay.pump(now: Date)"), Some("CodexInputRelay.pump"));
    assert_eq!(key_of("pump #1 () in followSessionWaitEvents(x: Int) -> ()"), Some("pump #1 () in followSessionWaitEvents"));
    assert_eq!(key_of("not a function"), None);
    let syms = vec![
        (0x10, "runSupervised(a: Int)".to_string()),
        (0x20, "closure #1 in runSupervised(a: Int)".to_string()),
        (0x30, "partial apply for runSupervised(a: Int)".to_string()),
        (0x40, "runSupervisedHelper(a: Int)".to_string()),
    ];
    assert_eq!(resolve(&syms, "runSupervised"), [(0x10, "runSupervised(a: Int)")]);
    assert!(resolve(&syms, "pumpClaudeSupervisor").is_empty());
}

#[test]
fn the_census_skips_comment_lines_as_the_original_did() {
    let grep = "TallyCLI/A.swift:3:    usleep(1)\nTallyCLI/B.swift:4:    // usleep(2)\nTallyCLI/C.swift:9:  x // while true: loop\n";
    // C: the text after the first ":" is " loop", which is not a comment line, so C counts (the original's quirk).
    assert_eq!(census_files(grep).unwrap(), BTreeSet::from(["TallyCLI/A.swift".to_string(), "TallyCLI/C.swift".to_string()]));
    assert!(census_files("Binary file TallyCLI/X.swift matches").is_err());
}

fn accounted() -> BTreeSet<String> {
    TARGETS.iter().map(|t| t.1).chain(EXCLUDED.iter().map(|e| e.0)).map(String::from).collect()
}

#[test]
fn the_tables_reconcile_when_the_census_finds_exactly_them() {
    assert_eq!(accounted().len(), 47);
    assert_eq!(EXCLUDED.len(), 37);
    assert_eq!(TARGETS.iter().map(|t| t.1).collect::<BTreeSet<_>>().len(), 10);
    assert!(reconcile(&accounted(), |_| true).is_empty());
    for (file, reason) in EXCLUDED {
        assert!(!reason.is_empty() && !reason.contains('\u{2014}'), "{file}");
    }
    let names: BTreeSet<_> = EXCLUDED.iter().map(|e| e.0).collect();
    assert_eq!(names.len(), EXCLUDED.len(), "duplicate EXCLUDED row");
}

#[test]
fn both_interrupt_serve_files_are_accounted_and_the_send_bridge_row_is_gone() {
    let census = accounted();
    for f in ["TallyCLI/CodexInterruptServe.swift", "TallyCLI/SessionInterruptServe.swift"] {
        assert!(census.contains(f));
    }
    assert!(!census.contains("TallyCLI/SessionSendBridge.swift"));
}

#[test]
fn unaccounted_stale_and_missing_files_are_each_reported() {
    let mut files = accounted();
    files.insert("TallyCLI/New.swift".into());
    files.remove("TallyCLI/UpdateCommand.swift");
    let problems = reconcile(&files, |f| f != "TallyCLI/SupervisorChild.swift");
    assert_eq!(
        problems,
        [
            "UNACCOUNTED TallyCLI/New.swift: loops/sleeps found, in neither TARGETS nor EXCLUDED",
            "STALE TallyCLI/UpdateCommand.swift: in EXCLUDED but the census no longer finds it",
            "MISSING TallyCLI/SupervisorChild.swift: a TARGETS source file does not exist",
        ]
    );
}

#[test]
fn a_binary_that_cannot_be_read_stops_the_gate() {
    let mut out = Vec::new();
    assert!(check("/nonexistent/tally-stackgate-test-binary", &mut out).is_err());
}
