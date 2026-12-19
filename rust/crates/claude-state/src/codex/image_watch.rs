//! Whether the Codex executable a window started from has been replaced on disk (#34). Homebrew's Codex
//! cask puts each release in its own folder (`<prefix>/Caskroom/codex/<version>/bin/codex`, with the
//! helper `codex-code-mode-host` beside it) and deletes the old folder on upgrade, so a window still
//! running the old release can no longer start a command.
//!
//! The judgement is the file's own `(st_dev, st_ino)`, never a version string or an mtime: the entry the
//! window was launched through (`/opt/homebrew/bin/codex`) is resolved again every sample, and only a
//! COMPLETE package (the executable and its helper both runnable, inside a cask layout) that is a different
//! file from the baseline counts, and only after two samples in a row agree on it. A symlink or hard link
//! that leads to the same file is not a replacement. Everything else waits: a dangling entry, a half
//! installed package, a path outside the layout, a candidate that comes and goes.
//!
//! NAMED BLIND SPOT: only the cask layout is covered (the prefix may be anything, the folder names are
//! fixed); an npm or curl install has no per-version folder to lose, so it has no baseline and never fires.

use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// The helper that has to sit beside a complete candidate.
pub const HELPER: &str = "codex-code-mode-host";
/// Consecutive samples that must agree on one candidate.
const CONFIRM_SAMPLES: u8 = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct FileIdentity {
    pub dev: u64,
    pub ino: u64,
}

impl std::fmt::Display for FileIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}:{}", self.dev, self.ino)
    }
}

fn identity(path: &Path) -> Option<FileIdentity> {
    fs::metadata(path).ok().map(|m| FileIdentity { dev: m.dev(), ino: m.ino() })
}

fn runnable(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// `.../Caskroom/codex/<version>/bin/codex`
fn cask_layout(real: &Path) -> bool {
    let names: Vec<_> = real.components().rev().take(5).map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    names.len() == 5 && names[0] == "codex" && names[1] == "bin" && names[3] == "codex" && names[4] == "Caskroom"
}

/// The file the entry leads to now, when it is a complete package.
fn complete_candidate(entry: &Path) -> Option<FileIdentity> {
    let real = fs::canonicalize(entry).ok()?;
    (cask_layout(&real) && runnable(&real) && runnable(&real.with_file_name(HELPER))).then(|| identity(&real))?
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct ImageWatch {
    entry: PathBuf,
    baseline: FileIdentity,
    pending: Option<(FileIdentity, u8)>,
    attempted: Vec<FileIdentity>,
}

impl ImageWatch {
    /// The baseline is the file `entry` leads to right now, taken just before the window's child is
    /// spawned from it. None when that file is not in a cask layout: such a window is never covered.
    pub fn start(entry: &Path) -> Option<Self> {
        let real = fs::canonicalize(entry).ok()?;
        let baseline = cask_layout(&real).then(|| identity(&real))??;
        Some(Self { entry: entry.to_path_buf(), baseline, pending: None, attempted: Vec::new() })
    }

    /// One sample, taken every two seconds by the supervisor tick.
    pub fn observe(&mut self) {
        self.pending = match complete_candidate(&self.entry) {
            Some(id) if id != self.baseline && !self.attempted.contains(&id) => match self.pending {
                Some((seen, n)) if seen == id => Some((id, n.saturating_add(1).min(CONFIRM_SAMPLES))),
                _ => Some((id, 1)),
            },
            _ => None,
        };
    }

    /// The candidate two samples in a row agreed on, which has not been attempted yet.
    pub fn replaced(&self) -> Option<FileIdentity> {
        self.pending.filter(|(_, n)| *n >= CONFIRM_SAMPLES).map(|(id, _)| id)
    }

    /// Spends this window's one attempt at the confirmed candidate; None (and nothing spent) without one.
    pub fn attempt(&mut self) -> Option<FileIdentity> {
        let id = self.replaced()?;
        self.attempted.push(id);
        self.pending = None;
        Some(id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    /// A scratch prefix with the cask layout; `release` installs one version folder.
    struct Prefix(PathBuf);
    static N: AtomicU32 = AtomicU32::new(0);

    impl Prefix {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!("tally-image-watch-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
            fs::create_dir_all(root.join("bin")).unwrap();
            Self(root)
        }
        fn entry(&self) -> PathBuf {
            self.0.join("bin/codex")
        }
        fn bin_dir(&self, version: &str) -> PathBuf {
            self.0.join("Caskroom/codex").join(version).join("bin")
        }
        fn write_exe(path: &Path, body: &str) {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, body).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        /// A complete release: a separate file (new inode) for the executable and the helper.
        fn release(&self, version: &str) {
            Self::write_exe(&self.bin_dir(version).join("codex"), &format!("codex {version}"));
            Self::write_exe(&self.bin_dir(version).join(HELPER), "helper");
        }
        /// Points the entry at a version's executable, atomically.
        fn point(&self, version: &str) {
            let tmp = self.0.join("bin/.next");
            let _ = fs::remove_file(&tmp);
            std::os::unix::fs::symlink(self.bin_dir(version).join("codex"), &tmp).unwrap();
            fs::rename(&tmp, self.entry()).unwrap();
        }
        fn sample(&self, watch: &mut ImageWatch, times: usize) {
            for _ in 0..times {
                watch.observe();
            }
        }
    }

    impl Drop for Prefix {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn started(p: &Prefix) -> ImageWatch {
        p.release("1.0");
        p.point("1.0");
        ImageWatch::start(&p.entry()).expect("cask layout gives a baseline")
    }

    #[test]
    fn the_same_file_never_fires() {
        let p = Prefix::new();
        let mut w = started(&p);
        p.sample(&mut w, 5);
        assert_eq!(w.replaced(), None);
        // A new folder whose executable is a hard link to the same file is the same file.
        fs::create_dir_all(p.bin_dir("1.1")).unwrap();
        fs::hard_link(p.bin_dir("1.0").join("codex"), p.bin_dir("1.1").join("codex")).unwrap();
        fs::hard_link(p.bin_dir("1.0").join(HELPER), p.bin_dir("1.1").join(HELPER)).unwrap();
        p.point("1.1");
        p.sample(&mut w, 5);
        assert_eq!(w.replaced(), None, "same (dev, ino) through another path is no replacement");
    }

    #[test]
    fn a_new_inode_fires_after_two_agreeing_samples_only() {
        let p = Prefix::new();
        let mut w = started(&p);
        p.release("2.0");
        p.point("2.0");
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), None, "one sample is not enough");
        p.sample(&mut w, 1);
        let fired = w.replaced().expect("second agreeing sample");
        assert_eq!(Some(fired), identity(&p.bin_dir("2.0").join("codex")));
    }

    #[test]
    fn same_path_same_size_same_mtime_with_a_new_inode_still_fires() {
        let p = Prefix::new();
        let mut w = started(&p);
        // Rewrite the version-1.0 executable as a new file under the same name: copy, then rename over it.
        let exe = p.bin_dir("1.0").join("codex");
        let tmp = p.bin_dir("1.0").join("codex.new");
        fs::copy(&exe, &tmp).unwrap();
        fs::rename(&tmp, &exe).unwrap();
        p.sample(&mut w, 2);
        assert!(w.replaced().is_some(), "a replaced file at the same path is a new inode");
    }

    #[test]
    fn a_missing_entry_or_candidate_waits_and_the_old_file_vanishing_changes_nothing() {
        let p = Prefix::new();
        let mut w = started(&p);
        // The old release is deleted and the entry dangles: nothing to compare yet.
        fs::remove_dir_all(p.0.join("Caskroom/codex/1.0")).unwrap();
        p.sample(&mut w, 4);
        assert_eq!(w.replaced(), None);
        // The new release lands and the entry moves: two samples later it fires, against the kept baseline.
        p.release("2.0");
        p.point("2.0");
        p.sample(&mut w, 2);
        assert!(w.replaced().is_some());
    }

    #[test]
    fn a_half_installed_candidate_waits_until_the_helper_is_runnable() {
        let p = Prefix::new();
        let mut w = started(&p);
        Prefix::write_exe(&p.bin_dir("2.0").join("codex"), "codex 2.0");
        p.point("2.0");
        p.sample(&mut w, 4);
        assert_eq!(w.replaced(), None, "no helper");
        let helper = p.bin_dir("2.0").join(HELPER);
        fs::write(&helper, "helper").unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o644)).unwrap();
        p.sample(&mut w, 4);
        assert_eq!(w.replaced(), None, "a helper that is not executable");
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o755)).unwrap();
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), None, "counting starts when the package is complete");
        p.sample(&mut w, 1);
        assert!(w.replaced().is_some());
    }

    #[test]
    fn candidates_that_come_and_go_or_differ_never_confirm() {
        let p = Prefix::new();
        let mut w = started(&p);
        p.release("2.0");
        p.release("3.0");
        // A, then B, then B: only B's second sample confirms, and it confirms B.
        p.point("2.0");
        p.sample(&mut w, 1);
        p.point("3.0");
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), None, "A then B");
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), identity(&p.bin_dir("3.0").join("codex")));
        // A fresh watch: candidate, then the entry gone, then the candidate again, restarts the count.
        let mut w = ImageWatch::start(&p.entry()).unwrap();
        p.point("2.0");
        p.sample(&mut w, 1);
        fs::remove_file(p.entry()).unwrap();
        p.sample(&mut w, 1);
        p.point("2.0");
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), None, "A, gone, A is one sample, not two");
        // Back on the baseline clears a pending candidate.
        let mut w = started_again(&p);
        p.point("2.0");
        p.sample(&mut w, 1);
        p.point("1.0");
        p.sample(&mut w, 1);
        p.point("2.0");
        p.sample(&mut w, 1);
        assert_eq!(w.replaced(), None);
    }

    fn started_again(p: &Prefix) -> ImageWatch {
        p.point("1.0");
        ImageWatch::start(&p.entry()).unwrap()
    }

    #[test]
    fn a_candidate_outside_the_cask_layout_never_fires_and_a_window_outside_it_has_no_baseline() {
        let p = Prefix::new();
        let mut w = started(&p);
        let other = p.0.join("elsewhere");
        Prefix::write_exe(&other.join("codex"), "codex");
        Prefix::write_exe(&other.join(HELPER), "helper");
        let tmp = p.0.join("bin/.next");
        std::os::unix::fs::symlink(other.join("codex"), &tmp).unwrap();
        fs::rename(&tmp, p.entry()).unwrap();
        p.sample(&mut w, 4);
        assert_eq!(w.replaced(), None);
        assert!(ImageWatch::start(&p.entry()).is_none(), "a baseline outside the layout is refused");
        assert!(ImageWatch::start(&p.0.join("bin/missing")).is_none());
    }

    #[test]
    fn a_candidate_is_attempted_once_and_only_when_confirmed() {
        let p = Prefix::new();
        let mut w = started(&p);
        p.release("2.0");
        p.point("2.0");
        p.sample(&mut w, 1);
        assert_eq!(w.attempt(), None, "nothing confirmed, nothing spent");
        p.sample(&mut w, 1);
        let id = w.attempt().expect("confirmed");
        assert_eq!(w.replaced(), None);
        p.sample(&mut w, 6);
        assert_eq!(w.replaced(), None, "the same candidate is not tried again");
        // Another new file is a different candidate and is evaluated afresh.
        p.release("3.0");
        p.point("3.0");
        p.sample(&mut w, 2);
        assert!(w.replaced().is_some_and(|next| next != id));
    }
}
