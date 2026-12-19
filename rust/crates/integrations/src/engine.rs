//! The removal engine. `plan` says what a run would do (read-only); `execute` takes the receipt
//! lock, refuses a plan whose receipt has moved on, writes the batch to the receipt's journal and
//! works through it; `resume` finishes a batch a killed run left behind.
//!
//! Every item is written down as `removing` (with one more attempt) BEFORE its operation runs, and
//! as its result right after, so a run killed anywhere leaves a receipt that says how far it got:
//! settled items are never touched again, and only the item caught in the middle is repeated (its
//! operation is idempotent: a repeat that finds the work done reports `absent`). When every item
//! is down, the old Codex and Harness receipts are retired if all of theirs are settled, the old
//! `manifest.json` is projected, and the journal is marked done.
use crate::receipt::schema::{new_uuid, Item, Journal, Kind, LastError, Phase, State};
use crate::receipt::{self, iso8601, legacy, schema::Receipt, store, Env};
use dispatch::{Dispatcher, Done, Legacy};
use std::path::Path;

mod dispatch;
mod plan;
pub use plan::{plan, Plan, Scope, Skipped, EXECUTABLE};

#[derive(Debug)]
pub enum Error {
    /// The receipt could not be read or written, or another process holds its lock (`LockBusy`).
    Receipt(receipt::Error),
    /// The receipt changed after the plan was made; plan again.
    StalePlan,
    /// A batch a killed run left is still open; `resume` finishes it before anything new runs.
    BatchInFlight,
    /// A candidate has the id of a receipt item but another owner or edition, or is not this owner's.
    OwnerConflict(String),
}

impl From<receipt::Error> for Error {
    fn from(e: receipt::Error) -> Self {
        Error::Receipt(e)
    }
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Receipt(e.into())
    }
}

/// A point of a run, reported after the step before it is on disk. Tests stop a real process at
/// one to see what a kill there leaves behind.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Checkpoint<'a> {
    /// The batch is in the journal; nothing has been touched.
    Planned,
    /// The item is `removing` on disk; its operation has not run.
    Removing(&'a str),
    /// The operation ran; its result is not on disk yet.
    Applied(&'a str),
    /// The item's result is on disk.
    Settled(&'a str),
    /// Every item is settled; the old receipts and the manifest are not closed yet.
    Closing,
}

pub struct Options<'a> {
    /// Whether a CLI link's destination is the one this Tally build owns (plan D5; the product
    /// supplies the real test, so a Homebrew link is never taken).
    pub points_at_ours: &'a dyn Fn(&Path) -> bool,
    pub checkpoint: &'a dyn Fn(Checkpoint<'_>),
}

impl<'a> Options<'a> {
    pub fn new(points_at_ours: &'a dyn Fn(&Path) -> bool) -> Options<'a> {
        Options { points_at_ours, checkpoint: &|_| {} }
    }
}

#[derive(Debug, Default)]
pub struct Report {
    pub op_id: String,
    /// Each item of the batch and the state it ended in, in execution order.
    pub items: Vec<(String, State)>,
    /// Items still owed without having failed (the `.zshenv` block while a shim script is left).
    pub waiting: Vec<String>,
    /// Old receipts this run retired: `codex-hooks`, `harness-tools`.
    pub retired: Vec<&'static str>,
    /// Whether the old `manifest.json` was rewritten.
    pub projected: bool,
    /// Why a closing step did not happen (a lock, an old receipt, a manifest that was refused).
    pub problems: Vec<String>,
    /// Every item settled and no closing step had a problem.
    pub complete: bool,
}

fn persist(lock: &store::Lock, env: &Env, receipt: &mut Receipt) -> Result<(), Error> {
    receipt.updated_at = iso8601(env.now);
    Ok(store::save(lock, receipt)?)
}

fn set_journal(receipt: &mut Receipt, f: impl FnOnce(&mut Journal)) {
    if let Some(j) = receipt.journal.as_mut() {
        f(j);
    }
}

/// Runs a plan. Takes the receipt lock without waiting (`LockBusy` when another process has it).
pub fn execute(env: &Env, plan: &Plan, opts: &Options) -> Result<Report, Error> {
    let lock = store::acquire(&env.tally_dir)?;
    let exists = store::receipt_path(&env.tally_dir).exists();
    let mut receipt = store::load(&env.tally_dir, env.now)?;
    if plan.generation != exists.then(|| receipt.generation.clone()) {
        return Err(Error::StalePlan);
    }
    if receipt.journal.as_ref().is_some_and(|j| j.phase != Phase::Done) {
        return Err(Error::BatchInFlight);
    }
    if plan.ids.is_empty() {
        return Ok(Report { complete: true, ..Report::default() });
    }
    plan::admit(env, &mut receipt, plan)?;
    receipt.journal = Some(Journal {
        op_id: new_uuid(),
        phase: Phase::Planned,
        started_at: iso8601(env.now),
        item_ids: plan.ids.clone(),
        extra: Default::default(),
    });
    persist(&lock, env, &mut receipt)?;
    (opts.checkpoint)(Checkpoint::Planned);
    run(env, opts, &lock, receipt)
}

/// Finishes the batch a killed run left open, from the receipt as it is on disk now; settled items
/// stay as they are. Nothing open: an empty, complete report.
pub fn resume(env: &Env, opts: &Options) -> Result<Report, Error> {
    let lock = store::acquire(&env.tally_dir)?;
    let receipt = store::load(&env.tally_dir, env.now)?;
    match &receipt.journal {
        Some(j) if j.phase != Phase::Done => run(env, opts, &lock, receipt),
        _ => Ok(Report { complete: true, ..Report::default() }),
    }
}

/// `removing` on disk, one attempt more, before the operation runs.
fn mark_removing(lock: &store::Lock, env: &Env, receipt: &mut Receipt, i: usize) -> Result<(), Error> {
    receipt.items[i].state = State::Removing;
    receipt.items[i].attempts += 1;
    persist(lock, env, receipt)
}

fn settle(item: &mut Item, done: Done, at: &str) {
    item.last_error = None;
    item.state = match done {
        Done::Removed => State::Removed,
        Done::Absent => State::Absent,
        Done::KeptForeign => State::KeptForeign,
        Done::Waiting => State::Installed,
        Done::Failed { kind, message } => {
            item.last_error = Some(LastError { kind, message, at: at.to_string() });
            State::Failed
        }
    };
}

fn run(env: &Env, opts: &Options, lock: &store::Lock, mut receipt: Receipt) -> Result<Report, Error> {
    let journal = receipt.journal.clone().expect("run is given an open journal");
    let ids = journal.item_ids.clone();
    let mut kinds = Vec::new();
    for id in &ids {
        let item = receipt.items.iter().find(|i| i.id == *id);
        kinds.push(item.ok_or_else(|| receipt::Error::InvalidReceipt(format!("journal names unknown item {id}")))?.kind);
    }
    if journal.phase == Phase::Planned {
        set_journal(&mut receipt, |j| j.phase = Phase::Executing);
        persist(lock, env, &mut receipt)?;
    }
    let wants = |k: Kind| kinds.contains(&k);
    let root = dispatch::harness_root(env);
    let harness = dispatch::harness_lock(&root, wants(Kind::HarnessFile));
    let session = Legacy { codex: dispatch::codex_session(env, wants(Kind::CodexHooks)), tools: dispatch::tools_session(&harness, &root) };
    let dispatcher = Dispatcher { env, opts, legacy: &session };
    let at = iso8601(env.now);

    for (n, id) in ids.iter().enumerate() {
        let i = receipt.items.iter().position(|x| x.id == *id).expect("checked above");
        if !receipt.items[i].state.pending() {
            continue;
        }
        let same = plan::leader(&receipt, &ids[..n], &receipt.items[i]).map(|l| (l.state, l.last_error.clone()));
        if let Some((state, last_error)) = same {
            let item = &mut receipt.items[i];
            (item.attempts, item.state, item.last_error) = (item.attempts + 1, state, last_error);
        } else {
            mark_removing(lock, env, &mut receipt, i)?;
            (opts.checkpoint)(Checkpoint::Removing(id));
            let done = dispatcher.run(&receipt.items[i]);
            (opts.checkpoint)(Checkpoint::Applied(id));
            settle(&mut receipt.items[i], done, &at);
        }
        persist(lock, env, &mut receipt)?;
        (opts.checkpoint)(Checkpoint::Settled(id));
    }

    (opts.checkpoint)(Checkpoint::Closing);
    let (mut retired, mut problems) = (Vec::new(), Vec::new());
    let mut closed = |what: &'static str, r: Option<Result<Result<bool, String>, &String>>| match r {
        Some(Ok(Ok(true))) => retired.push(what),
        Some(Ok(Err(e))) => problems.push(format!("{what}: {e}")),
        Some(Err(e)) => problems.push(format!("{what}: {e}")),
        _ => {}
    };
    closed("codex-hooks", session.codex.as_ref().map(|c| c.as_ref().map(|l| dispatch::retire_codex(l, env, &receipt.items))));
    closed("harness-tools", session.tools.as_ref().map(|t| t.as_ref().map(|t| dispatch::retire_tools(t, &journal.op_id, &receipt.items))));
    let projected = legacy::project_manifest_file(lock, env, &receipt.items).unwrap_or_else(|e| {
        problems.push(format!("manifest projection: {e:?}"));
        false
    });
    set_journal(&mut receipt, |j| j.phase = Phase::Done);
    persist(lock, env, &mut receipt)?;

    let states: Vec<(String, State)> = ids.iter().filter_map(|id| receipt.items.iter().find(|i| i.id == *id)).map(|i| (i.id.clone(), i.state)).collect();
    let complete = problems.is_empty() && states.iter().all(|(_, s)| !s.pending());
    let waiting = states.iter().filter(|(_, s)| *s == State::Installed).map(|(id, _)| id.clone()).collect();
    Ok(Report { op_id: journal.op_id, items: states, waiting, retired, projected, problems, complete })
}
