//! Project routing for the desktop reconnect menu. A space's initial folder can
//! be inherited from an unrelated tab. Live, bound sessions take precedence.
use super::{core, focus_pane, local_pane, Desktop, LIMIT};
use crate::{binding::Binding, host, proc_tty, tmux};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

#[derive(Debug, PartialEq, Eq, Clone)]
pub struct Space {
    pub id: Option<String>,
    pub name: String,
    pub folder: String,
    pub project: String,
}

pub enum Route {
    Pane(String),
    Choose(Vec<Space>),
}

fn directory(path: &str) -> Option<PathBuf> {
    let p = Path::new(path);
    if !p.is_absolute() || !p.is_dir() {
        return None;
    }
    let path = p.canonicalize().ok()?;
    path.file_name()?;
    Some(path)
}

// Keep independent worktrees and nested repositories distinct. A subdirectory
// of a checkout belongs to that checkout, even if its name happens to match another repo.
fn root(path: &Path) -> &Path {
    path.ancestors().find(|p| p.join(".git").exists()).unwrap_or(path)
}

#[derive(Default)]
struct Projects {
    owners: HashMap<String, PathBuf>,
    cwd: HashMap<String, PathBuf>,
}

impl Projects {
    fn choices(&self, list: &Value, path: &Path) -> Option<Vec<Space>> {
        let project = path.to_str()?;
        let base = root(path);
        let name = base.file_name()?.to_str()?;
        let mut matches = vec![];
        let mut named = vec![];
        let mut ids = HashSet::new();
        for space in list["spaces"].as_array()? {
            if !space.get("machine")?.is_null() {
                continue;
            }
            let id = space["id"].as_str()?.trim();
            if id.is_empty() || !ids.insert(id) {
                return None;
            }
            let label = space["name"].as_str()?;
            let folder = space["folder"].as_str()?;
            let mut owners = HashSet::new();
            let mut same_cwd = false;
            for tab in space["tabs"].as_array()? {
                for item in tab["terminals"].as_array()? {
                    let terminal = item["terminal"].as_str()?;
                    if let Some(owner) = self.owners.get(terminal) {
                        owners.insert(owner.as_path());
                    }
                    same_cwd |= self.cwd.get(terminal).is_some_and(|cwd| cwd == base);
                }
            }
            let same_name = label.eq_ignore_ascii_case(name);
            let same_folder = directory(folder).is_some_and(|p| root(&p) == base);
            let candidate = Space {
                id: Some(id.into()),
                name: if label.is_empty() { name } else { label }.into(),
                folder: folder.into(),
                project: project.into(),
            };
            if owners.contains(base) || (owners.is_empty() && (same_folder || (same_name && same_cwd))) {
                matches.push(candidate);
            } else if owners.is_empty() && same_name {
                // Names alone are suggestions, never a silent match across checkouts.
                named.push(candidate);
            }
        }
        if matches.is_empty() {
            named.push(Space {
                id: None,
                name: name.into(),
                folder: project.into(),
                project: project.into(),
            });
            return Some(named);
        }
        Some(matches)
    }
}

// Desktop starts argv inside a login shell. A nested client must still be in
// that terminal's foreground process group, not a background or nested PTY.
fn displays(root: u32, client: u32) -> bool {
    if root == client {
        return true;
    }
    #[cfg(target_os = "macos")]
    if proc_tty::is_same_or_descendant(client, root) {
        if let (Some(shell), Some(child)) = (proc_tty::bsd_info(root), proc_tty::bsd_info(client)) {
            return shell.e_tdev != u32::MAX && shell.e_tdev == child.e_tdev && child.e_tpgid == child.pbi_pgid;
        }
    }
    false
}

impl Desktop<'_> {
    /// Only read live records from the local Core. Neither an address in a
    /// different core nor a stale supervisor sidecar establishes ownership.
    pub fn route(
        &self,
        state: &Path,
        binding: &Binding,
        checkout: Option<&str>,
        read_checkout: impl Fn(u32, &str) -> Option<String>,
        focus: bool,
    ) -> Option<Route> {
        if self.pid == 0 {
            return None;
        }
        let socket = self.home.join(".local/state/herdr-core/default/default.sock");
        let (mut conn, hello) = core::connect_within(&socket, false, LIMIT).ok()?;
        let live = conn.call("terminal.list", json!({})).ok()?;
        let terms = live["terminals"].as_array()?;
        let mut projects = Projects::default();
        let mut local = HashMap::new();
        for raw in terms {
            let Some(t) = core::Terminal::from_json(raw) else { continue };
            if !t.live || t.address.contains('/') {
                continue;
            }
            if let Some(path) = raw["cwd"].as_str().and_then(directory) {
                projects.cwd.insert(t.address.clone(), root(&path).into());
            }
            local.insert(t.address.clone(), t);
        }

        // A kept session may already be displayed by a Herdr tab created on
        // an earlier click. Match the live tmux client, never the Tally address.
        let clients = tmux::pane_clients(binding)?;
        if !clients.is_empty() {
            let list = self.request(json!({"ls":true}))?;
            let mut existing = local
                .values()
                .filter(|t| t.pid.is_some_and(|pid| clients.iter().any(|&c| displays(pid, c))) && local_pane(&list, &t.address).is_some());
            if let Some(t) = existing.next() {
                if existing.next().is_some() {
                    return None;
                }
                let pane = focus_pane(&t.address, focus, |msg| self.request(msg))?;
                let now = core::Terminal::from_json(&conn.get_raw(&t.address).ok()?)?;
                if now != *t || !tmux::pane_clients(binding)?.iter().any(|&c| now.pid.is_some_and(|pid| displays(pid, c))) {
                    return None;
                }
                return Some(Route::Pane(pane));
            }
        }

        let path = directory(checkout?)?;
        for entry in std::fs::read_dir(state).ok()?.flatten() {
            let file = entry.file_name();
            let Some(pid) = file
                .to_str()
                .and_then(|s| s.strip_suffix(host::NATIVE_SUFFIX))
                .and_then(|s| s.parse::<u32>().ok())
            else {
                continue;
            };
            let Some(start) = proc_tty::start_text(pid) else { continue };
            let Some(n) = host::native_read(state, pid, &start) else {
                continue;
            };
            if !n.core_bound() || n.socket.as_deref().map(Path::new) != Some(&socket) {
                continue;
            }
            let Some(t) = n.terminal.as_ref().and_then(|id| local.get(id)) else {
                continue;
            };
            if core::verify_core(&n, &hello.core_id, t, pid, &core::REAL).is_err() {
                continue;
            }
            if let Some(owner) = read_checkout(pid, &start).as_deref().and_then(directory) {
                projects.owners.insert(t.address.clone(), root(&owner).into());
            }
        }
        let list = self.request(json!({"ls":true}))?;
        Some(Route::Choose(projects.choices(&list, &path)?))
    }

    /// The caller reconstructs the menu under a lock and compares the entire
    /// chosen record again. Creating a space starts its first tab in one call.
    pub fn reconnect(&self, choices: &[Space], target: &Space, helper: &Path, address: &str) -> bool {
        if !choices.contains(target) || !helper.is_absolute() || !helper.is_file() {
            return false;
        }
        let argv = json!([helper, "attach", address]);
        let request = match &target.id {
            Some(id) => json!({"do":"tab.new","args":{"space":id,"folder":target.project,"argv":argv,"focus":true}}),
            None => {
                json!({"do":"space.new","args":{"machine":"","name":target.name,"folder":target.project,"argv":argv,"focus":true}})
            }
        };
        let Some(reply) = self.request(request) else { return false };
        let Some(id) = reply["space"].as_str().filter(|s| !s.is_empty()) else {
            return false;
        };
        target.id.as_deref().is_none_or(|expected| expected == id)
            && ["terminal", "tab"]
                .iter()
                .all(|key| reply[key].as_str().is_some_and(|s| !s.is_empty()))
    }
}

#[cfg(test)]
mod tests;
