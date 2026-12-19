//! What the lenient reader allocates. The hot path is a screen with no `T` and no `C` on any line (every
//! screen-gate read of a busy window): nothing is allocated. A screen with a line that could open the
//! dialog but holds no dialog body allocates (the body is read as one packed run): counted below, not zero.
use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};
use tally_owner_dialog::stage;

struct Counting;
static ALLOCS: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 {
        ALLOCS.fetch_add(1, Ordering::Relaxed);
        unsafe { System.alloc(l) }
    }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
        unsafe { System.dealloc(p, l) }
    }
}

#[global_allocator]
static A: Counting = Counting;

fn allocations(text: &str) -> (Option<tally_owner_dialog::Stage>, usize) {
    let before = ALLOCS.load(Ordering::Relaxed);
    let got = stage(text);
    (got, ALLOCS.load(Ordering::Relaxed) - before)
}

// One test, because the counter is global to the process.
#[test]
fn allocations_per_read() {
    let line = "lorem ipsum dolor ".repeat(10);
    let busy: String = (0..60).map(|i| format!("  line {i} {line}\n")).collect();

    // The fast exit: no line holds a `T` or a `C`, so nothing is allocated.
    assert_eq!(allocations(&busy), (None, 0));

    // A candidate title with no dialog body under it. Measured 2026-12-09 (rustc 1.99, any host):
    // 10 for the ask title, 9 for the confirmation title; a ceiling, so a change that allocates more is seen.
    let ask_title = format!("{busy}  This session belongs to another account\n");
    let confirm_title = format!("{busy}  Copy this session to a@b.example?\n");
    let (got, used) = allocations(&ask_title);
    assert_eq!(got, None);
    assert!(used <= 10, "ask title without a body: {used} allocations");
    let (got, used) = allocations(&confirm_title);
    assert_eq!(got, None);
    assert!(used <= 9, "confirmation title without a body: {used} allocations");
}
