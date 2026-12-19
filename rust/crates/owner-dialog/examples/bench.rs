//! `cargo run --release -p tally_owner_dialog --example bench`: the lenient reader's time per read on
//! the screens the Swift reader was measured on (12-09: 1234 us on a 60x200 screen with no dialog).
use std::time::Instant;

fn measure(name: &str, text: &str) {
    for _ in 0..200 {
        std::hint::black_box(tally_owner_dialog::stage(std::hint::black_box(text)));
    }
    let mut us: Vec<f64> = (0..2000)
        .map(|_| {
            let t = Instant::now();
            std::hint::black_box(tally_owner_dialog::stage(std::hint::black_box(text)));
            t.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    us.sort_by(|a, b| a.total_cmp(b));
    let at = |p: f64| us[((us.len() as f64 * p) as usize).min(us.len() - 1)];
    println!("{name:<34} {:>6} B  p50 {:>7.2} us  p90 {:>7.2}  p99 {:>7.2}  max {:>7.2}", text.len(), at(0.5), at(0.9), at(0.99), us[us.len() - 1]);
}

fn measure_proof(name: &str, text: &str, to: &str) {
    let run = || {
        std::hint::black_box(tally_owner_dialog::proof(std::hint::black_box(text), to, None)).ok();
    };
    for _ in 0..200 {
        run();
    }
    let mut us: Vec<f64> = (0..2000)
        .map(|_| {
            let t = Instant::now();
            run();
            t.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    us.sort_by(|a, b| a.total_cmp(b));
    let at = |p: f64| us[((us.len() as f64 * p) as usize).min(us.len() - 1)];
    println!("proof {name:<28} {:>6} B  p50 {:>7.2} us  p90 {:>7.2}  p99 {:>7.2}  max {:>7.2}  -> {:?}", text.len(), at(0.5), at(0.9), at(0.99), us[us.len() - 1], tally_owner_dialog::proof(text, to, None).is_ok());
}

fn main() {
    let line = "lorem ipsum dolor ".repeat(10);
    let busy: String = (0..60).map(|i| format!("  line {i} {line}\n")).collect();
    let rule = "─".repeat(44);
    let ask = format!(
        "{rule}\n  This session belongs to another account\n\n  Started as    another account\n  Logged in as  a@b.example\n\n  ❯ Exit Claude Code\n    Change login\n    Copy to a@b.example and continue\n\n  Enter to confirm · Esc to exit\n"
    );
    measure("60x200 no dialog", &busy);
    measure("60x200 + ask dialog", &format!("{busy}{ask}"));
    measure("60x200 + border + composer", &format!("{busy}{rule}\n  ❯ \n{rule}\n  ? for shortcuts\n"));
    measure("ask dialog alone", &ask);
    // The proving reader, on the three sizes the lenient one is also read at: 507 B and 1129 B are real
    // captures (herdr, tmux), 11.5 KB is a 60x200 busy screen with the dialog under it.
    let herdr = include_str!("../../../../tests/supervisor/fixtures/herdr-owner-dialog-read-2026-12-08.txt");
    let tmux = include_str!("../../../../tests/supervisor/fixtures/owner-dialog-tmux-2026-12-08.txt");
    measure("lenient herdr capture", herdr.trim());
    measure("lenient tmux capture", tmux);
    measure_proof("herdr capture", herdr.trim(), "account-b@example.com");
    measure_proof("tmux capture", tmux, "account-b@example.com");
    let ask_to = "a@b.example";
    measure_proof("ask dialog alone", &ask, ask_to);
    measure_proof("60x200 + ask dialog", &format!("{busy}{ask}"), ask_to);
}
