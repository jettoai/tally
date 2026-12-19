//! The judgement of a report's sender, driven with the kernel's answers handed in: a sender of another
//! user, and a parent that changes between the two reads of its chain. The real kernel cannot be made to
//! produce either on demand, so the logic is given its own `Kernel`.

use std::cell::Cell;
use std::path::PathBuf;
use tally_terminal_host::claude_start::channel::{vet, Config, Kernel, Packet};
use tally_terminal_host::claude_start::peer::Stamp;

fn stamp(pid: u32, start: &str) -> Stamp {
    Stamp { pid, start: start.into() }
}

fn packet(pid: u32) -> Packet {
    Packet { v: 1, nonce: "n".into(), pid, event: "SessionStart".into(), source: "startup".into(), session_id: "i".into(), transcript_path: "/p".into(), cwd: "/c".into() }
}

fn cfg() -> Config {
    Config { nonce: "n".into(), supervisor: stamp(10, "s"), reporter_exe: std::env::current_exe().unwrap(), base: PathBuf::new() }
}

/// Answers a test chooses: who the user is, and what each successive read of the chain says.
struct Fake {
    euid: u32,
    chains: Vec<Option<Vec<Stamp>>>,
    reads: Cell<usize>,
}

impl Kernel for Fake {
    fn euid(&self) -> u32 {
        self.euid
    }
    fn exe(&self, _pid: u32) -> Option<PathBuf> {
        std::env::current_exe().ok()
    }
    fn chain(&self, _pid: u32, _top: u32) -> Option<Vec<Stamp>> {
        let at = self.reads.get();
        self.reads.set(at + 1);
        self.chains[at.min(self.chains.len() - 1)].clone()
    }
}

fn real_chain() -> Vec<Stamp> {
    vec![stamp(30, "r"), stamp(20, "c"), stamp(10, "s")]
}

#[test]
fn a_sender_of_another_user_is_refused_and_the_same_user_is_not() {
    let fake = |euid| Fake { euid, chains: vec![Some(real_chain())], reads: Cell::new(0) };
    assert_eq!(vet(packet(30), 501, 30, &cfg(), &fake(502)).err(), Some("other_user"));
    assert_eq!(vet(packet(30), 501, 30, &cfg(), &fake(501)).map(|(_, c)| c), Ok(real_chain()));
}

#[test]
fn a_chain_that_differs_between_its_two_reads_is_refused_whichever_read_differs() {
    let moved = vec![stamp(30, "r"), stamp(21, "other"), stamp(10, "s")];
    for chains in [
        vec![Some(real_chain()), Some(moved.clone())],
        vec![Some(moved.clone()), Some(real_chain())],
        // the second read cannot be made at all
        vec![Some(real_chain()), None],
        // the same answer twice, but not ending at this supervisor
        vec![Some(vec![stamp(30, "r"), stamp(20, "c"), stamp(10, "reused")]); 2],
    ] {
        let fake = Fake { euid: 501, chains, reads: Cell::new(0) };
        assert_eq!(vet(packet(30), 501, 30, &cfg(), &fake).err(), Some("chain_unproven"));
        assert_eq!(fake.reads.get(), 2, "the chain is read twice before it is believed");
    }
    // and two equal reads are believed
    let fake = Fake { euid: 501, chains: vec![Some(real_chain())], reads: Cell::new(0) };
    assert!(vet(packet(30), 501, 30, &cfg(), &fake).is_ok());
    assert_eq!(fake.reads.get(), 2);
}
