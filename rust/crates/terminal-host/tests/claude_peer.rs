//! Who stands where: the kernel's own answers about this process and its parent, and the judgement of a
//! reporter's chain against one spawn's supervisor and child. A process is its pid AND its start time.
#![cfg(target_os = "macos")]

use tally_terminal_host::claude_start::peer::{chain_to, standing, Stamp, Standing};

fn s(pid: u32, start: &str) -> Stamp {
    Stamp { pid, start: start.into() }
}

#[test]
fn a_chain_is_below_only_when_it_runs_through_exactly_this_child_under_exactly_this_supervisor() {
    let (sup, child) = (s(10, "a"), s(20, "b"));
    // (chain from the reporter up, steps allowed between reporter and child, the answer)
    for (chain, between, want) in [
        (vec![s(30, "c"), child.clone(), sup.clone()], 0, Standing::Below),
        // one tool process between: only when that many are allowed
        (vec![s(30, "c"), s(25, "d"), child.clone(), sup.clone()], 0, Standing::Elsewhere),
        (vec![s(30, "c"), s(25, "d"), child.clone(), sup.clone()], 1, Standing::Below),
        (vec![s(30, "c"), s(25, "d"), s(26, "e"), child.clone(), sup.clone()], 1, Standing::Elsewhere),
        // a sibling child of the same supervisor
        (vec![s(30, "c"), s(21, "b"), sup.clone()], 1, Standing::Elsewhere),
        // the same child pid reused later (other start time)
        (vec![s(30, "c"), s(20, "z"), sup.clone()], 1, Standing::Elsewhere),
        // the same supervisor pid reused
        (vec![s(30, "c"), child.clone(), s(10, "z")], 1, Standing::Elsewhere),
        // the child itself reporting, with nothing below it
        (vec![child.clone(), sup.clone()], 1, Standing::Elsewhere),
        // the child is not directly under the supervisor
        (vec![s(30, "c"), child.clone(), s(11, "q"), sup.clone()], 0, Standing::Elsewhere),
        (vec![], 1, Standing::Elsewhere),
    ] {
        assert_eq!(standing(&chain, &sup, &child, between), want, "{chain:?} between={between}");
    }
}

#[test]
fn the_kernel_chain_of_this_process_reaches_its_parent_and_nobody_else() {
    let me = std::process::id();
    let parent = unsafe { libc::getppid() } as u32;
    let chain = chain_to(me, parent, 8).expect("a real chain");
    assert_eq!(chain.iter().map(|x| x.pid).collect::<Vec<_>>(), [me, parent]);
    assert_eq!(chain[0], Stamp::of(me).unwrap());
    assert_eq!(chain_to(me, me, 8).unwrap().len(), 1);
    // a process that is not an ancestor, a pid nobody has, and a walk that is too short to arrive
    assert_eq!(chain_to(me, u32::MAX - 1, 8), None);
    assert_eq!(chain_to(u32::MAX - 1, parent, 8), None);
    assert_eq!(chain_to(me, parent, 0), None);
    // a pid has one start time and it does not change
    assert_eq!(Stamp::of(me), Stamp::of(me));
    assert_eq!(Stamp::of(u32::MAX - 1), None);
}
