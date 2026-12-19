//! `shared_file::swap`: an outside write landing at every step must never be overwritten by our
//! bytes. Each cell writes to the file from inside the step callback (a real interleaving), with
//! both ways a program replaces a file. Expected values are the literals below, not derived.
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use tally_core::shared_file::{read, swap, swap_with, Step};

static N: AtomicUsize = AtomicUsize::new(0);

const ORIG: &[u8] = b"{\"enabled\":true,\"lineHours\":12}\n";
const REPL: &[u8] = b"{\"enabled\":true,\"lineHours\":72}\n";
const EXT_OFF: &[u8] = b"{\"enabled\":false,\"ext\":1}\n";
const EXT_ON: &[u8] = b"{\"enabled\":true,\"ext\":2}\n";
const EXT_LATE: &[u8] = b"{\"enabled\":false,\"ext\":3}\n";

struct Fix {
    dir: PathBuf,
    path: PathBuf,
}

impl Drop for Fix {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.dir, fs::Permissions::from_mode(0o755));
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn fix(initial: Option<&[u8]>) -> Fix {
    let dir = PathBuf::from(format!("/private/tmp/tally-sharedfile-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("idle-sleep.json");
    if let Some(b) = initial {
        fs::write(&path, b).unwrap();
    }
    Fix { dir, path }
}

#[derive(Clone, Copy, Debug)]
enum How {
    /// Write a sibling file, then rename it over `path`.
    Rename,
    /// Delete `path`, then create it fresh.
    Create,
    /// Truncate and rewrite the existing file.
    InPlace,
}

fn outside(path: &Path, how: How, bytes: &[u8]) {
    match how {
        How::Rename => {
            let tmp = path.with_file_name("outside.tmp");
            fs::write(&tmp, bytes).unwrap();
            fs::rename(&tmp, path).unwrap();
        }
        How::Create => {
            let _ = fs::remove_file(path);
            File::create_new(path).unwrap().write_all(bytes).unwrap();
        }
        How::InPlace => fs::write(path, bytes).unwrap(),
    }
}

fn names(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    v.sort();
    v
}

const CLEAN: [&str; 2] = ["idle-sleep.json", "idle-sleep.json.lock"];

#[test]
fn undisturbed_swap_publishes_and_visits_every_step_in_order() {
    let f = fix(Some(ORIG));
    let mut seen = Vec::new();
    let r = swap_with(&f.path, ORIG, REPL, &mut |s| seen.push(s));
    assert!(r.swapped);
    assert_eq!(r.current.as_deref(), Some(REPL));
    assert_eq!(fs::read(&f.path).unwrap(), REPL);
    assert_eq!(seen, [Step::Locked, Step::Staged, Step::Taken, Step::Compared, Step::Published]);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn stale_expected_writes_nothing() {
    let f = fix(Some(EXT_OFF));
    let r = swap(&f.path, ORIG, REPL);
    assert!(!r.swapped);
    assert_eq!(r.current.as_deref(), Some(EXT_OFF));
    assert_eq!(fs::read(&f.path).unwrap(), EXT_OFF);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn absent_file_counts_as_empty() {
    let f = fix(None);
    assert!(!swap(&f.path, ORIG, REPL).swapped);
    assert!(!f.path.exists());
    let r = swap(&f.path, b"", REPL);
    assert!(r.swapped);
    assert_eq!(fs::read(&f.path).unwrap(), REPL);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn outside_write_at_every_step_keeps_the_outside_bytes() {
    // Every cell runs and reports; a failing cell is named in the final message.
    let mut bad: Vec<String> = Vec::new();
    let steps = [Step::Locked, Step::Staged, Step::Taken, Step::Compared, Step::Published];
    for at in steps {
        for how in [How::Rename, How::Create] {
            for (label, bytes) in [("off", EXT_OFF), ("on", EXT_ON)] {
                let cell = format!("{at:?}/{how:?}/{label}");
                let f = fix(Some(ORIG));
                let (mut fired, mut visited, mut gap) = (0, Vec::new(), None);
                let r = swap_with(&f.path, ORIG, REPL, &mut |s| {
                    visited.push(s);
                    if s == Step::Taken {
                        gap = Some(!f.path.exists());
                    }
                    if s == at {
                        fired += 1;
                        outside(&f.path, how, bytes);
                    }
                });
                let on_disk = fs::read(&f.path).unwrap_or_default();
                let published = at == Step::Published;
                let ok = fired == 1
                    && gap == Some(true)
                    && r.swapped == published
                    && on_disk == bytes
                    && r.current.as_deref() == Some(if published { REPL } else { bytes })
                    && visited.contains(&Step::Published) == published
                    && names(&f.dir) == CLEAN;
                if !ok {
                    bad.push(format!("{cell}: fired={fired} gap={gap:?} swapped={} file={:?}", r.swapped, String::from_utf8_lossy(&on_disk)));
                }
            }
        }
    }
    assert!(bad.is_empty(), "failing cells:\n{}", bad.join("\n"));
}

#[test]
fn in_place_write_before_the_take_is_caught() {
    for at in [Step::Locked, Step::Staged] {
        let f = fix(Some(ORIG));
        let r = swap_with(&f.path, ORIG, REPL, &mut |s| {
            if s == at {
                outside(&f.path, How::InPlace, EXT_OFF);
            }
        });
        assert!(!r.swapped, "{at:?}");
        assert_eq!(fs::read(&f.path).unwrap(), EXT_OFF, "{at:?}");
        assert_eq!(names(&f.dir), CLEAN);
    }
}

#[test]
fn staged_bytes_exist_before_the_take_and_the_file_is_gone_in_the_gap() {
    let f = fix(Some(ORIG));
    let new = f.dir.join("idle-sleep.json.new");
    let taken = f.dir.join("idle-sleep.json.taken");
    let mut checked = 0;
    swap_with(&f.path, ORIG, REPL, &mut |s| match s {
        Step::Locked => assert!(!new.exists() && f.path.exists()),
        Step::Staged => {
            assert_eq!(fs::read(&new).unwrap(), REPL);
            assert_eq!(fs::read(&f.path).unwrap(), ORIG);
            checked += 1;
        }
        Step::Taken => {
            assert!(!f.path.exists());
            assert_eq!(fs::read(&taken).unwrap(), ORIG);
            checked += 1;
        }
        _ => {}
    });
    assert_eq!(checked, 2);
}

#[test]
fn put_back_keeps_an_outside_file_that_appeared_after_the_take() {
    for late in [Step::Taken, Step::Compared] {
        let f = fix(Some(ORIG));
        let r = swap_with(&f.path, ORIG, REPL, &mut |s| {
            if s == Step::Locked {
                outside(&f.path, How::Rename, EXT_OFF);
            }
            if s == late {
                outside(&f.path, How::Create, EXT_LATE);
            }
        });
        assert!(!r.swapped, "{late:?}");
        assert_eq!(fs::read(&f.path).unwrap(), EXT_LATE, "{late:?}");
        assert_eq!(names(&f.dir), CLEAN, "{late:?}");
    }
}

#[test]
fn put_back_restores_the_taken_file_when_the_path_stayed_empty() {
    let f = fix(Some(ORIG));
    let r = swap_with(&f.path, REPL, EXT_ON, &mut |_| {});
    assert!(!r.swapped);
    assert_eq!(fs::read(&f.path).unwrap(), ORIG);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn leftover_taken_file_is_restored_by_read_and_by_swap() {
    let taken = |f: &Fix| f.dir.join("idle-sleep.json.taken");
    let f = fix(Some(ORIG));
    fs::rename(&f.path, taken(&f)).unwrap();
    assert_eq!(read(&f.path).as_deref(), Some(ORIG));
    assert_eq!(names(&f.dir), CLEAN);

    let f = fix(Some(ORIG));
    fs::rename(&f.path, taken(&f)).unwrap();
    assert!(swap(&f.path, ORIG, REPL).swapped);
    assert_eq!(fs::read(&f.path).unwrap(), REPL);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn a_process_dying_in_the_gap_is_recovered_on_the_next_read() {
    let f = fix(Some(ORIG));
    let died = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        swap_with(&f.path, ORIG, REPL, &mut |s| {
            if s == Step::Taken {
                panic!("killed in the gap");
            }
        })
    }));
    assert!(died.is_err());
    assert!(!f.path.exists());
    assert_eq!(read(&f.path).as_deref(), Some(ORIG));
    assert_eq!(fs::read(&f.path).unwrap(), ORIG);
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn recovery_defers_to_an_outside_file_that_was_rebuilt() {
    let f = fix(Some(ORIG));
    fs::rename(&f.path, f.dir.join("idle-sleep.json.taken")).unwrap();
    fs::write(&f.path, EXT_OFF).unwrap();
    assert_eq!(read(&f.path).as_deref(), Some(EXT_OFF));
    assert_eq!(names(&f.dir), CLEAN);
}

#[test]
fn read_only_directory_writes_nothing_and_leaves_no_residue() {
    // With the lock file already there the swap reaches the staging step and fails there; without
    // it the lock file cannot be created and the swap stops at the lock.
    for lock_exists in [true, false] {
        let f = fix(Some(ORIG));
        if lock_exists {
            File::create(f.dir.join("idle-sleep.json.lock")).unwrap();
        }
        fs::set_permissions(&f.dir, fs::Permissions::from_mode(0o555)).unwrap();
        let before = names(&f.dir);
        let mut seen = Vec::new();
        let r = swap_with(&f.path, ORIG, REPL, &mut |s| seen.push(s));
        assert!(!r.swapped, "lock_exists={lock_exists}");
        // Without the lock file the lock is not had, so the file is not read at all.
        assert_eq!(r.current.as_deref(), if lock_exists { Some(ORIG) } else { None });
        assert_eq!(seen, if lock_exists { vec![Step::Locked] } else { vec![] });
        assert_eq!(fs::read(&f.path).unwrap(), ORIG);
        assert_eq!(names(&f.dir), before);
    }
}

#[test]
fn a_held_lock_blocks_the_write_after_a_bounded_wait() {
    let f = fix(Some(ORIG));
    let holder = fs::OpenOptions::new().create(true).write(true).truncate(false).open(f.dir.join("idle-sleep.json.lock")).unwrap();
    holder.try_lock().unwrap();
    let mut seen = Vec::new();
    let t = Instant::now();
    let r = swap_with(&f.path, ORIG, REPL, &mut |s| seen.push(s));
    assert!(t.elapsed() >= Duration::from_millis(400) && t.elapsed() < Duration::from_secs(10), "{:?}", t.elapsed());
    assert!(!r.swapped);
    assert_eq!(r.current, None);
    assert!(seen.is_empty());
    assert_eq!(fs::read(&f.path).unwrap(), ORIG);
    drop(holder);
    assert!(swap(&f.path, ORIG, REPL).swapped);
}

/// Two threads each own one key and run read, edit, swap 1,000 times. A read is either None
/// (lock not had) or a whole file; an empty read means the swap gap leaked.
fn hammer(pause: Duration) -> (usize, Fix) {
    let f = fix(Some(b"a=0\nb=0\n"));
    let path = f.path.as_path();
    let edit = |key: &'static str, other: &'static str| {
        let mut nones = 0;
        for i in 1..=1000 {
            loop {
                let Some(cur) = read(path) else {
                    nones += 1;
                    continue;
                };
                let text = String::from_utf8(cur.clone()).unwrap();
                assert!(text.contains("a=") && text.contains("b="), "read saw {text:?}");
                let keep = text.lines().find(|l| l.starts_with(other)).unwrap().to_string();
                let mine = format!("{key}={i}");
                let next = if key == "a" { format!("{mine}\n{keep}\n") } else { format!("{keep}\n{mine}\n") };
                let r = swap(path, &cur, next.as_bytes());
                if let Some(c) = &r.current {
                    assert!(!c.is_empty(), "swap reported an empty file");
                }
                if r.swapped {
                    break;
                }
            }
            std::thread::sleep(pause);
        }
        nones
    };
    let nones = std::thread::scope(|s| {
        let a = s.spawn(|| edit("a", "b="));
        let b = s.spawn(|| edit("b", "a="));
        a.join().unwrap() + b.join().unwrap()
    });
    assert_eq!(fs::read(path).unwrap(), b"a=1000\nb=1000\n");
    assert_eq!(names(&f.dir), CLEAN);
    (nones, f)
}

#[test]
fn two_threads_editing_different_keys_never_lose_one_another() {
    hammer(Duration::from_millis(2));
}

/// No pause: the flock is unfair and polled, so one side can time out and read None. It must
/// never read a file as empty.
#[test]
fn two_threads_without_a_pause_read_none_or_a_whole_file_never_empty() {
    let (nones, _f) = hammer(Duration::ZERO);
    eprintln!("reads that returned None under starvation: {nones}");
}

#[test]
fn a_lock_held_elsewhere_makes_read_none_and_swap_report_no_current() {
    let f = fix(Some(ORIG));
    let holder = fs::OpenOptions::new().create(true).write(true).truncate(false).open(f.dir.join("idle-sleep.json.lock")).unwrap();
    holder.try_lock().unwrap();
    assert_eq!(read(&f.path), None);
    let r = swap(&f.path, ORIG, REPL);
    assert!(!r.swapped);
    assert_eq!(r.current, None);
    assert_eq!(fs::read(&f.path).unwrap(), ORIG);
    drop(holder);
    assert_eq!(read(&f.path).as_deref(), Some(ORIG));
}

/// The app's retry loop in miniature: edit what was read, swap, on a lost race read again.
/// An outside write lands inside every attempt; whatever the cap, the file ends as the outside's.
fn replay(cap: usize, outsiders: &[&[u8]]) -> (Vec<u8>, usize) {
    let f = fix(Some(ORIG));
    let (mut seen, mut published, mut k) = (read(&f.path).unwrap(), 0, 0);
    for _ in 0..cap {
        let mut next = seen.clone();
        next.extend_from_slice(b"edit\n");
        let r = swap_with(&f.path, &seen, &next, &mut |s| {
            if s == Step::Locked && k < outsiders.len() {
                outside(&f.path, How::Rename, outsiders[k]);
                k += 1;
            }
        });
        if r.swapped {
            published += 1;
            break;
        }
        seen = r.current.unwrap();
    }
    (fs::read(&f.path).unwrap(), published)
}

#[test]
fn fifth_counterexample_four_outside_writes_ending_off_stays_off_at_any_cap() {
    let w: [&[u8]; 4] = [b"{\"enabled\":true,\"ext\":1}\n", b"{\"enabled\":true,\"ext\":2}\n", b"{\"enabled\":true,\"ext\":3}\n", EXT_OFF];
    for cap in [1, 2, 3, 4, 8] {
        let (file, published) = replay(cap, &w);
        if cap <= 4 {
            assert_eq!(file, w[cap - 1], "cap {cap}");
            assert_eq!(published, 0, "cap {cap}: published over an outside write");
        } else {
            assert_eq!(published, 1, "cap 8 retries until the file is quiet");
            assert_eq!(file, [EXT_OFF, b"edit\n"].concat());
        }
    }
}

#[test]
fn source_has_one_rename_onto_taken_and_three_hard_link_entry_points() {
    let src = include_str!("../src/shared_file.rs");
    assert_eq!(src.matches("fs::rename(").count(), 1);
    assert_eq!(src.matches("hard_link(").count(), 3);
}
