//! Where the pieces of an installed Tally sit relative to each other.
use std::path::{Path, PathBuf};

/// The directory, next to the `tally` entry, that holds the Swift CLI it forwards to.
/// The Swift binary keeps the file name `tally` because the kernel names a process after its
/// file, and the supervisor registry, reload and worktree teardown recognise supervisors by that
/// name. Must match `swiftCLIDirectoryName` in TallyCLI/SupervisorRuntime.swift
/// (tests/run-entry-tests.sh compares the two).
pub const SWIFT_CLI_DIR: &str = "swift";

/// The Swift CLI for an entry binary at `entry` (already resolved through symlinks).
pub fn swift_cli(entry: &Path) -> Option<PathBuf> {
    Some(entry.parent()?.join(SWIFT_CLI_DIR).join("tally"))
}

/// The `tally` link the app installs on the user's PATH.
pub const CLI_SYMLINK: &str = "/usr/local/bin/tally";

/// Tally's own state directory under `home`. Takes `home` as a parameter: callers decide where
/// home is, so a test can never reach the real one by accident.
pub fn tally_dir(home: &Path) -> PathBuf {
    home.join(".tally")
}

/// The user's zsh startup file, where the shim block lives.
pub fn zshenv(home: &Path) -> PathBuf {
    home.join(".zshenv")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sits_in_the_swift_directory_beside_the_entry() {
        let entry = Path::new("/Applications/Tally.app/Contents/Helpers/tally");
        assert_eq!(swift_cli(entry).unwrap(),
                   Path::new("/Applications/Tally.app/Contents/Helpers/swift/tally"));
    }

    #[test]
    fn state_paths_hang_off_the_given_home() {
        let home = Path::new("/h");
        assert_eq!(tally_dir(home), Path::new("/h/.tally"));
        assert_eq!(zshenv(home), Path::new("/h/.zshenv"));
        assert_eq!(CLI_SYMLINK, "/usr/local/bin/tally");
    }
}
