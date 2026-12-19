//! What a run would do: which receipt items it touches and in what order. Read-only; the order is
//! the execution order (completion before the CLI link, every shim before the `.zshenv` block).
use super::Error;
use crate::receipt::schema::{Item, Kind, Receipt, State};
use crate::receipt::{store, Env};
use std::path::{Path, PathBuf};

/// The kinds the engine removes, in the order it removes them. `shared-link` (package 8) and
/// `unknown-legacy` are kept and listed instead.
pub const EXECUTABLE: [Kind; 11] = [
    Kind::SettingsHook,
    Kind::StatusLine,
    Kind::McpServer,
    Kind::CodexHooks,
    Kind::HarnessFile,
    Kind::SkillFile,
    Kind::PromptCommand,
    Kind::CompletionFile,
    Kind::CliSymlink,
    Kind::ShimScript,
    Kind::ZshenvBlock,
];

/// The components of the shim scripts; selecting one pulls in the `.zshenv` block they share.
const SHIM_COMPONENTS: [&str; 2] = ["claudeShim", "codexShim"];

#[derive(Debug, Clone, Default)]
pub struct Scope {
    /// Component keys to remove; None is every component.
    pub components: Option<Vec<String>>,
    /// Targets the caller found on the accounts signed in now. Unioned with the receipt, which still
    /// reaches the accounts signed out; one the receipt already has (same id) is not added again.
    pub candidates: Vec<Item>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Skipped {
    pub id: String,
    pub reason: &'static str,
}

#[derive(Debug, Clone)]
pub struct Plan {
    /// The receipt generation this was made against; None when no receipt existed yet.
    pub generation: Option<String>,
    /// Item ids in execution order.
    pub ids: Vec<String>,
    /// The caller's candidates the receipt does not have yet; `execute` adds them.
    pub candidates: Vec<Item>,
    pub skipped: Vec<Skipped>,
}

fn kind_rank(kind: Kind) -> usize {
    EXECUTABLE.iter().position(|k| *k == kind).unwrap_or(EXECUTABLE.len())
}

/// A candidate that clashes with the receipt (same id, other owner or edition) or does not belong
/// to this owner at all is refused, never merged over.
pub(super) fn merge<'a>(env: &Env, receipt: &'a Receipt, candidates: &[Item]) -> Result<Vec<Item>, Error> {
    let mut fresh: Vec<Item> = Vec::new();
    for c in candidates {
        let theirs = (c.owner.as_str(), c.edition);
        if theirs != (env.owner.as_str(), env.edition) {
            return Err(Error::OwnerConflict(c.id.clone()));
        }
        match receipt.items.iter().find(|i| i.id == c.id) {
            Some(have) if (have.owner.as_str(), have.edition) != theirs => return Err(Error::OwnerConflict(c.id.clone())),
            Some(_) => {}
            None if fresh.iter().all(|f| f.id != c.id) => fresh.push(c.clone()),
            None => {}
        }
    }
    Ok(fresh)
}

pub fn plan(env: &Env, scope: &Scope) -> Result<Plan, Error> {
    let exists = store::receipt_path(&env.tally_dir).exists();
    let receipt = store::load(&env.tally_dir, env.now)?;
    let fresh = merge(env, &receipt, &scope.candidates)?;
    let all: Vec<&Item> = receipt.items.iter().chain(&fresh).collect();
    let wanted = |component: &str| scope.components.as_ref().is_none_or(|c| c.iter().any(|w| w == component));
    let shims_selected = all.iter().any(|i| SHIM_COMPONENTS.contains(&i.component.as_str()) && wanted(&i.component));
    let (mut ids, mut skipped) = (Vec::new(), Vec::new());
    for item in &all {
        let selected = wanted(&item.component) || (item.kind == Kind::ZshenvBlock && shims_selected);
        if !selected {
            continue;
        }
        match item.kind {
            Kind::SharedLink => skipped.push(Skipped { id: item.id.clone(), reason: "shared-link waits for package 8" }),
            Kind::UnknownLegacy => skipped.push(Skipped { id: item.id.clone(), reason: "unknown legacy entry, kept" }),
            _ if (item.owner.as_str(), item.edition) != (env.owner.as_str(), env.edition) => {
                skipped.push(Skipped { id: item.id.clone(), reason: "another owner's item" })
            }
            _ if item.state.pending() => ids.push(*item),
            _ => {}
        }
    }
    ids.sort_by_key(|i| kind_rank(i.kind));
    let ids: Vec<String> = ids.iter().map(|i| i.id.clone()).collect();
    let candidates = fresh.into_iter().filter(|c| ids.contains(&c.id)).collect();
    Ok(Plan { generation: exists.then(|| receipt.generation.clone()), ids, candidates, skipped })
}

/// Puts the plan's new candidates into the receipt and makes the batch's `failed` items `installed`
/// again, so that inside the batch "failed" only ever means "failed in this run" (the error text
/// stays until the item is settled).
pub(super) fn admit(env: &Env, receipt: &mut Receipt, plan: &Plan) -> Result<(), Error> {
    let fresh = merge(env, receipt, &plan.candidates)?;
    receipt.items.extend(fresh);
    for id in &plan.ids {
        let item = receipt.items.iter_mut().find(|i| i.id == *id).ok_or(Error::StalePlan)?;
        if item.state == State::Failed {
            item.state = State::Installed;
        }
    }
    Ok(())
}

/// Where the item really lives: symlinks resolved, the nearest existing ancestor standing in for a
/// path that is not there. A CLI link is the link itself, so only its folder is resolved.
fn physical(item: &Item) -> PathBuf {
    let path = Path::new(&item.target);
    let (base, name) = match (item.kind, path.parent(), path.file_name()) {
        (Kind::CliSymlink, Some(parent), Some(name)) => (parent, Some(name)),
        _ => (path, None),
    };
    let mut tail = Vec::new();
    let mut cur = base.to_path_buf();
    let resolved = loop {
        if let Ok(real) = std::fs::canonicalize(&cur) {
            break tail.iter().rev().fold(real, |acc, part: &std::ffi::OsString| acc.join(part));
        }
        match (cur.file_name().map(|n| n.to_os_string()), cur.parent().map(Path::to_path_buf)) {
            (Some(n), Some(parent)) => {
                tail.push(n);
                cur = parent;
            }
            _ => break base.to_path_buf(),
        }
    };
    name.map_or(resolved.clone(), |n| resolved.join(n))
}

/// An earlier item of the batch that is the same thing on disk (same kind and component, same
/// physical file) and has been settled: its result stands for this one.
pub(super) fn leader<'a>(receipt: &'a Receipt, earlier: &[String], item: &Item) -> Option<&'a Item> {
    let key = physical(item);
    earlier
        .iter()
        .filter_map(|id| receipt.items.iter().find(|i| i.id == *id))
        .find(|i| i.kind == item.kind && i.component == item.component && !i.state.pending() && physical(i) == key)
}
