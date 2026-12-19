//! Which executables are coding agents. THE EXECUTABLE'S REAL PATH decides, never the process name:
//! a name is whatever the program calls itself, a helper named `codex-code-mode-host` and a lookalike
//! `/tmp/claude` both carry one. An interpreter (node, bun, deno, python) is an agent only through
//! argument 1, and what is kept of that argument is a yes/no from the test below, nothing else.
//!
//! This table is an allow-list (design 19.2 M1, M3, M9): an agent installed anywhere else is not
//! listed. When a provider moves its binary, add the new path here and to the tests that pin it.

use crate::proc::{Probe, ProcRow};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Provider {
    Claude,
    Codex,
    Gemini,
}

impl Provider {
    pub fn name(self) -> &'static str {
        match self {
            Provider::Claude => "claude",
            Provider::Codex => "codex",
            Provider::Gemini => "gemini",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Interactive,
    Headless,
    Service,
    DesktopApp,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Interactive => "interactive",
            Kind::Headless => "headless",
            Kind::Service => "service",
            Kind::DesktopApp => "desktop_app",
        }
    }
}

/// Where an agent executable lives decides what kind of agent it is.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Place {
    Plain,
    /// Inside an app bundle under /Applications (ChatGPT.app's embedded Codex).
    DesktopApp,
    /// Codex's own background service directory.
    ServiceDir,
}

/// npm installs: the interpreter runs a script, so the script's tail names the provider.
const NPM_SCRIPTS: [(Provider, &str); 4] = [
    (Provider::Claude, "@anthropic-ai/claude-code/cli.js"),
    (Provider::Codex, "@openai/codex/bin/codex.js"),
    (Provider::Gemini, "@google/gemini-cli/dist/index.js"),
    // Homebrew's node runs the symlink as typed: `node /opt/homebrew/bin/gemini` (same allow-list
    // trust as an executable at `/bin/gemini` in `by_path`).
    (Provider::Gemini, "/bin/gemini"),
];

const INTERPRETERS: [&str; 3] = ["node", "bun", "deno"];

fn basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn is_interpreter(exe: &str) -> bool {
    let b = basename(exe);
    INTERPRETERS.contains(&b) || b.starts_with("python")
}

/// The provider an executable path names on its own, with where it lives.
fn by_path(exe: &str, home: &str) -> Option<(Provider, Place)> {
    let place = if exe.starts_with("/Applications/") {
        Place::DesktopApp
    } else if exe.contains("/app-server-daemon/") {
        Place::ServiceDir
    } else {
        Place::Plain
    };
    // Claude Code: the app bundle the installer keeps, or one of its version binaries.
    if exe.ends_with("/ClaudeCode.app/Contents/MacOS/claude") || exe.starts_with(&format!("{home}/.local/share/claude/versions/")) {
        return Some((Provider::Claude, place));
    }
    // Codex: Homebrew and npm installs end in /bin/codex, a Caskroom copy sits under /Caskroom/codex/,
    // and the one inside a desktop app is CodexCLI.app/Contents/MacOS/codex.
    let codex = basename(exe) == "codex"
        && (exe.ends_with("/bin/codex") || exe.contains("/Caskroom/codex/") || exe.contains("/@openai/codex/") || (place == Place::DesktopApp && exe.ends_with(".app/Contents/MacOS/codex")));
    if codex {
        return Some((Provider::Codex, place));
    }
    exe.ends_with("/bin/gemini").then_some((Provider::Gemini, place))
}

/// The provider and kind of the process `row`, None when it is not a coding agent. Argument 1 is
/// asked of the probe only for an interpreter, or for Codex to tell its service from its terminal UI.
pub fn identify(probe: &dyn Probe, row: &ProcRow, home: &str) -> Option<(Provider, Kind)> {
    let exe = row.exe.as_deref()?;
    let (provider, place) = match by_path(exe, home) {
        Some(found) => found,
        None if is_interpreter(exe) => {
            let provider = NPM_SCRIPTS.iter().find(|(_, tail)| probe.argv1_matches(row.pid, &|a| a.ends_with(tail)))?.0;
            (provider, Place::Plain)
        }
        None => return None,
    };
    let kind = match place {
        Place::DesktopApp => Kind::DesktopApp,
        Place::ServiceDir => Kind::Service,
        Place::Plain if provider == Provider::Codex && probe.argv1_matches(row.pid, &|a| a == "app-server") => Kind::Service,
        Place::Plain if row.tty_dev.is_some() => Kind::Interactive,
        Place::Plain => Kind::Headless,
    };
    Some((provider, kind))
}

/// `/opt/homebrew/bin/codex` or `/opt/homebrew/Caskroom/codex/<one version>/bin/codex`.
// shortcut: only Apple-silicon Homebrew prefixes, add /usr/local when an Intel user reports a missing Codex
fn is_homebrew_codex(path: &str) -> bool {
    path == "/opt/homebrew/bin/codex"
        || path.strip_prefix("/opt/homebrew/Caskroom/codex/").and_then(|p| p.strip_suffix("/bin/codex")).is_some_and(|v| !v.is_empty() && v != ".." && !v.contains('/'))
}

/// `identify` for the machine-wide census, which also sees what `proc_pidpath` cannot name and what
/// only borrows an agent's binary: a Codex that outlived the Homebrew upgrade replacing its file (path
/// unreadable, so the saved exec path is asked), and the ugrep Claude embeds (same binary, argv[0] `ugrep`).
pub fn identify_for_census(probe: &dyn Probe, row: &ProcRow, home: &str) -> Option<(Provider, Kind)> {
    if row.exe.is_none() {
        if row.comm != "codex" {
            return None;
        }
        let (saved, _) = probe.exec_head(row.pid)?;
        if !is_homebrew_codex(&saved) {
            return None;
        }
        let restored = ProcRow { exe: Some(saved), ..row.clone() };
        return identify(probe, &restored, home).filter(|(p, _)| *p == Provider::Codex);
    }
    let found = identify(probe, row, home)?;
    let ugrep = found.0 == Provider::Claude && probe.exec_head(row.pid).is_some_and(|(_, argv0)| argv0 == "ugrep");
    (!ugrep).then_some(found)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{row, FakeProbe};

    const HOME: &str = "/Users/u";

    fn id(probe: &FakeProbe, exe: &str, tty: bool) -> Option<(Provider, Kind)> {
        identify(probe, &row(7, 1, exe, tty), HOME)
    }

    #[test]
    fn real_paths_seen_on_the_machine_are_pinned() {
        let p = FakeProbe::default();
        let claude = "/Users/u/.local/share/claude/ClaudeCode.app/Contents/MacOS/claude";
        assert_eq!(id(&p, claude, true), Some((Provider::Claude, Kind::Interactive)));
        assert_eq!(id(&p, claude, false), Some((Provider::Claude, Kind::Headless)));
        assert_eq!(id(&p, "/Users/u/.local/share/claude/versions/2.1.336", true), Some((Provider::Claude, Kind::Interactive)));
        assert_eq!(id(&p, "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex", true), Some((Provider::Codex, Kind::Interactive)));
        let chatgpt = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex";
        assert_eq!(id(&p, chatgpt, false), Some((Provider::Codex, Kind::DesktopApp)));
        let daemon = "/Users/u/.codex/packages/app-server-daemon/releases/0.174.0-aarch64-apple-darwin/bin/codex";
        assert_eq!(id(&p, daemon, false), Some((Provider::Codex, Kind::Service)));
    }

    #[test]
    fn a_helper_and_a_lookalike_outside_the_catalog_are_not_agents() {
        let p = FakeProbe::default();
        assert_eq!(id(&p, "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex-code-mode-host", true), None);
        assert_eq!(id(&p, "/tmp/work/claude", true), None);
        assert_eq!(id(&p, "/tmp/work/codex", true), None);
        assert_eq!(id(&p, "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", false), None);
    }

    #[test]
    fn an_interpreter_is_an_agent_only_through_argument_one() {
        let mut p = FakeProbe::default();
        p.argv1.insert(7, "/Users/u/.npm/lib/node_modules/@anthropic-ai/claude-code/cli.js".into());
        assert_eq!(id(&p, "/opt/homebrew/bin/node", true), Some((Provider::Claude, Kind::Interactive)));
        assert_eq!(id(&p, "/opt/homebrew/bin/node", false), Some((Provider::Claude, Kind::Headless)));
        p.argv1.insert(7, "/Users/u/app/server.js".into());
        assert_eq!(id(&p, "/opt/homebrew/bin/node", true), None);
    }

    #[test]
    fn codex_with_app_server_as_its_verb_is_a_service() {
        let mut p = FakeProbe::default();
        p.argv1.insert(7, "app-server".into());
        assert_eq!(id(&p, "/opt/homebrew/bin/codex", false), Some((Provider::Codex, Kind::Service)));
    }
}
