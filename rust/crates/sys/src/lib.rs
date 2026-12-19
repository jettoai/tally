//! Platform layer: everything that differs between macOS and Windows lives here, behind
//! functions the rest of the workspace calls without cfg of its own. Starts with paths; the
//! credential, process, pty and watcher layers arrive with the packages that move them.
#[cfg(unix)]
pub mod entry;
#[cfg(target_os = "macos")]
pub mod keeper;
pub mod fs;
pub mod paths;
pub mod route;
#[cfg(unix)]
pub mod hook_entry;

#[cfg(target_os = "macos")]
pub mod codex_update;
#[cfg(target_os = "macos")]
pub mod live_upgrade;
