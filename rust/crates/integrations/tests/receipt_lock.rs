#![cfg(unix)]
//! The receipt lock against a real second process, and the typed journal. The holder is this very
//! test binary re-run with `RECEIPT_LOCK_CHILD`; the parent waits for its ready line before it
//! tries, and every wait has a deadline so a lock that blocks fails the test instead of hanging it.
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;
use tally_integrations::receipt::legacy::import_legacy;
use tally_integrations::receipt::schema::{new_uuid, Edition, Journal, Phase, Receipt};
use tally_integrations::receipt::{store, Env, Error};

const DEADLINE: Duration = Duration::from_secs(20);

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-receipt-lock-{name}-{}", new_uuid()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Runs in the child process only; a plain run of the suite passes through it.
#[test]
fn lock_holder_child() {
    let Some(dir) = std::env::var_os("RECEIPT_LOCK_CHILD") else { return };
    let _lock = store::acquire(Path::new(&dir)).expect("child takes the lock");
    println!("LOCK-READY");
    // Hold until the parent closes our stdin or kills us.
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
}

struct Holder(Child);

impl Drop for Holder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Spawns the holder and returns once it has printed its ready line.
fn spawn_holder(tally_dir: &Path) -> Holder {
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "lock_holder_child", "--nocapture", "--test-threads=1"])
        .env("RECEIPT_LOCK_CHILD", tally_dir)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let out = child.stdout.take().unwrap();
    let holder = Holder(child);
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(out).lines().map_while(Result::ok) {
            // libtest prints "test <name> ... " first, so the marker lands at the end of that line.
            if line.contains("LOCK-READY") {
                let _ = tx.send(());
            }
        }
    });
    rx.recv_timeout(DEADLINE).expect("the child never reported the lock held");
    holder
}

/// `f` on a thread, so a call that blocks forever becomes a failed assertion.
fn within_deadline<T: Send + 'static>(what: &str, f: impl FnOnce() -> T + Send + 'static) -> T {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(f());
    });
    rx.recv_timeout(DEADLINE).unwrap_or_else(|_| panic!("{what} did not return: it waits for the lock"))
}

fn listing(tally_dir: &Path) -> Vec<(String, Vec<u8>)> {
    let mut all: Vec<_> = std::fs::read_dir(tally_dir.join("integrations")).unwrap().flatten()
        .map(|e| (e.file_name().to_string_lossy().into_owned(), std::fs::read(e.path()).unwrap_or_default()))
        .collect();
    all.sort();
    all
}

fn env(home: &Path) -> Env {
    Env::new(home.to_path_buf(), "me", Edition::Free, 1_796_601_600, "1.0.0")
}

#[test]
fn a_second_process_gets_lock_busy_and_changes_nothing() {
    let home = scratch("busy");
    let e = env(&home);
    // A receipt already on disk, so "unchanged" means its bytes, not an empty folder.
    let mut receipt = Receipt::empty("2026-12-07T00:00:00Z");
    store::save(&store::acquire(&e.tally_dir).unwrap(), &mut receipt).unwrap();
    let before = listing(&e.tally_dir);
    let inode = std::fs::metadata(e.tally_dir.join("integrations/.lock")).unwrap().ino();

    let holder = spawn_holder(&e.tally_dir);
    let dir = e.tally_dir.clone();
    assert!(matches!(within_deadline("acquire", move || store::acquire(&dir)), Err(Error::LockBusy)));
    let e2 = e.clone();
    assert!(matches!(within_deadline("import_legacy", move || import_legacy(&e2)), Err(Error::LockBusy)));
    assert_eq!(listing(&e.tally_dir), before, "a refused attempt must leave the folder as it was");

    // Killing the holder (no clean release) frees the same lock file.
    drop(holder);
    let lock = store::acquire(&e.tally_dir).expect("the lock is free once its holder is gone");
    assert_eq!(std::fs::metadata(e.tally_dir.join("integrations/.lock")).unwrap().ino(), inode);
    drop(lock);
    assert!(store::acquire(&e.tally_dir).is_ok(), "released on drop, not unlinked");
    assert_eq!(std::fs::metadata(e.tally_dir.join("integrations/.lock")).unwrap().ino(), inode);
}

#[test]
fn the_lock_file_is_private_and_a_symlink_is_an_io_error_not_busy() {
    let home = scratch("symlink");
    let e = env(&home);
    drop(store::acquire(&e.tally_dir).unwrap());
    let lock_path = e.tally_dir.join("integrations/.lock");
    assert_eq!(std::fs::metadata(&lock_path).unwrap().mode() & 0o777, 0o600);
    std::fs::remove_file(&lock_path).unwrap();
    let elsewhere = home.join("elsewhere");
    std::fs::write(&elsewhere, "x").unwrap();
    std::os::unix::fs::symlink(&elsewhere, &lock_path).unwrap();
    assert!(matches!(store::acquire(&e.tally_dir), Err(Error::Io(_))));
    assert_eq!(std::fs::read_to_string(&elsewhere).unwrap(), "x");
}

#[test]
fn generation_changes_only_with_a_substantive_change() {
    let home = scratch("generation");
    let e = env(&home);
    let lock = store::acquire(&e.tally_dir).unwrap();
    let mut receipt = store::load(&e.tally_dir, e.now).unwrap();
    store::save(&lock, &mut receipt).unwrap();
    let first = receipt.generation.clone();
    receipt.updated_at = "2027-01-01T00:00:00Z".into();
    store::save(&lock, &mut receipt).unwrap();
    assert_eq!(receipt.generation, first, "a new timestamp alone is not a change");
    receipt.journal = Some(journal(Phase::Planned, &["a"]));
    store::save(&lock, &mut receipt).unwrap();
    assert_ne!(receipt.generation, first);
    assert_eq!(store::load(&e.tally_dir, e.now).unwrap().generation, receipt.generation);
}

fn journal(phase: Phase, ids: &[&str]) -> Journal {
    Journal {
        op_id: "op-1".into(),
        phase,
        started_at: "2026-12-07T00:00:00Z".into(),
        item_ids: ids.iter().map(|s| s.to_string()).collect(),
        extra: Default::default(),
    }
}

fn write_receipt(e: &Env, journal_json: &str) {
    let dir = e.tally_dir.join("integrations");
    std::fs::create_dir_all(&dir).unwrap();
    let text = format!(
        r#"{{"schema":1,"generation":"g","updatedAt":"t","journal":{journal_json},"items":[]}}"#
    );
    std::fs::write(dir.join("receipt.json"), text).unwrap();
}

#[test]
fn journal_reads_null_keeps_unknown_members_and_rejects_bad_ones() {
    let home = scratch("journal");
    let e = env(&home);
    write_receipt(&e, "null");
    assert!(store::load(&e.tally_dir, e.now).unwrap().journal.is_none());

    write_receipt(&e, r#"{"opId":"o","phase":"executing","startedAt":"t","itemIds":["a","b"],"future":{"x":1}}"#);
    let mut receipt = store::load(&e.tally_dir, e.now).unwrap();
    assert_eq!(receipt.journal.as_ref().unwrap().phase, Phase::Executing);
    assert_eq!(receipt.journal.as_ref().unwrap().item_ids, ["a", "b"]);
    store::save(&store::acquire(&e.tally_dir).unwrap(), &mut receipt).unwrap();
    let text = std::fs::read_to_string(e.tally_dir.join("integrations/receipt.json")).unwrap();
    let doc: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(doc["journal"]["future"]["x"], 1, "an unknown journal member survives a rewrite");

    for bad in [
        r#"{"opId":"o","phase":"sleeping","startedAt":"t","itemIds":[]}"#,
        r#"{"opId":"o","phase":"planned","startedAt":"t","itemIds":["a","a"]}"#,
        r#"{"opId":"o","phase":"planned","startedAt":"t"}"#,
    ] {
        write_receipt(&e, bad);
        assert!(matches!(store::load(&e.tally_dir, e.now), Err(Error::InvalidReceipt(_))), "{bad}");
    }
}

#[test]
fn a_failed_write_leaves_the_stored_receipt_and_no_temp_file() {
    let home = scratch("rename");
    let e = env(&home);
    let lock = store::acquire(&e.tally_dir).unwrap();
    let mut receipt = Receipt::empty("t");
    // A folder where the receipt file belongs makes the final rename fail.
    let target = e.tally_dir.join("integrations/receipt.json");
    std::fs::create_dir_all(target.join("keep")).unwrap();
    assert!(matches!(store::save(&lock, &mut receipt), Err(Error::Io(_))));
    let names: Vec<_> = std::fs::read_dir(e.tally_dir.join("integrations")).unwrap().flatten()
        .map(|f| f.file_name().to_string_lossy().into_owned()).collect();
    assert!(names.iter().all(|n| !n.contains("tmp")), "{names:?}");
    assert!(target.join("keep").is_dir());
}
