//! Which terminal an agent runs in, read from its ancestors in the process table (design 19.1 step 6).
//! The nearest ancestor that is a multiplexer or a terminal app names the host. A user's tmux is
//! `tmux` here; telling a Tally private tmux apart takes its binding record, which the Swift side
//! holds (HostKind::TallyTmux), so a `tally` row can have that name put over this one.

use crate::proc::{ancestors, ProcRow};
use std::collections::HashMap;
use tally_terminal_host::host::HostKind;

const TERMINAL_APPS: [&str; 9] = ["Terminal", "iTerm", "Ghostty", "WezTerm", "kitty", "Alacritty", "Warp", "Visual Studio Code", "Cursor"];

/// The `.app` bundle name a path sits in (`/Applications/Ghostty.app/...` is `Ghostty`).
fn bundle(exe: &str) -> Option<&str> {
    exe.split('/').find_map(|s| s.strip_suffix(".app"))
}

pub fn label(row: &ProcRow, table: &HashMap<u32, &ProcRow>) -> String {
    if row.tty_dev.is_none() {
        return "none".into();
    }
    ancestors(row, table)
        .find_map(|p| {
            let exe = p.exe.as_deref()?;
            let multiplexer = match exe.rsplit('/').next() {
                Some("tmux") => Some(HostKind::UserTmux),
                Some("herdr-core") => Some(HostKind::HerdrCore),
                Some("herdr") => Some(HostKind::HerdrTui),
                _ => None,
            };
            multiplexer.map(HostKind::name).or_else(|| bundle(exe).filter(|a| TERMINAL_APPS.contains(a)))
        })
        .unwrap_or(HostKind::Unknown.name())
        .into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundle_names_come_from_the_path() {
        assert_eq!(bundle("/Applications/Ghostty.app/Contents/MacOS/ghostty"), Some("Ghostty"));
        assert_eq!(bundle("/Applications/Visual Studio Code.app/Contents/MacOS/Electron"), Some("Visual Studio Code"));
        assert_eq!(bundle("/opt/homebrew/bin/tmux"), None);
    }
}
