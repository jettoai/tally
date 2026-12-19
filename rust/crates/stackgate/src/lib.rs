//! Binary stack gate: every resident loop function in a shipped arm64 `tally` must leave sp where it
//! found it on every pass.
//!
//! Why a binary gate. The optimizer decides, per build, whether a resilient-size local in a loop body
//! gets a dynamic stack slot that nothing gives back before the next pass (dynamic `sub sp` after
//! `___chkstk_darwin`). Source review can not see that: 0.85.141 left 9 such slots per pass of the Claude
//! supervisor loop without a single source line changing in Supervisor.swift (B-5936), and every
//! supervisor ran out of its 8 MiB main stack 3 h 40 min after its last exec. So the shipped bytes are
//! what gets checked: for each function named in TARGETS, disassemble it, take every backward-branch
//! target as a loop head, and run the sp abstract interpreter (spflow) from the head.
//!
//! A head is RED when any of these holds: a back edge returns with sp different from the head's; two
//! paths join with different sp (the interpreter would stop following one of them, so it could hide a
//! leak behind the join); an indirect `br` (jump table) or an sp value it can not follow is reachable.
//! Anything it can not decide is red, never green. A target that resolves to no symbol is red too: a
//! rename or an inlined function must not make the gate silently check nothing. A tool that fails, or a
//! disassembly with no instruction in it, stops the gate with rc 1: nothing checked is never green.
pub mod asm;
pub mod binary;
pub mod population;
pub mod relnotes;
pub mod snapshot;
pub mod spflow;

#[cfg(test)]
mod relnotes_tests;
#[cfg(test)]
mod snapshot_tests;
#[cfg(test)]
mod tests;
