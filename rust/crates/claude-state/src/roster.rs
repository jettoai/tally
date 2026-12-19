//! Background-work roster (window-state pack C): which background Bash, Monitor and subagent tasks a
//! window has alive, from edges (start/end events) plus the roll call a turn end carries.
//!
//! Rules:
//! - A task is (namespace, conversation generation, id). An end strikes only its own id; a task of an
//!   older generation never counts in a newer one.
//! - Events apply in arrival order. `at` is used only to decide what a roll call covers.
//! - A roll call (`Census`) is a full list as of `at`: it retires older tasks it does not name. Only it
//!   can prove "none". Edges alone never do; with no roll call the count is unknown.
//! - Entries that cannot be reconciled (an end for a task never seen, an end for a task a count-only
//!   roll call retired, an expired Monitor) send the count back to unknown; the next roll call heals.
//! - The registry `shell` status is an existence signal handled by the judge; it is never added here.

use serde::{Serialize, Deserialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Ns {
    Agent,
    Task,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Class {
    Subagent,
    Shell,
    Monitor,
    Other,
}

impl Class {
    pub fn ns(self) -> Ns {
        if self == Class::Subagent { Ns::Agent } else { Ns::Task }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct TaskKey {
    pub ns: Ns,
    pub generation: u64,
    pub id: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Source {
    Hook,
    Transcript,
    Census,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum EndReason {
    Completed,
    Failed,
    Killed,
    /// "didn't finish before the previous session ended".
    Interrupted,
    /// A later roll call did not name it.
    Superseded,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CensusTask {
    pub class: Class,
    /// `None`: the roll call counted it without naming it.
    pub id: Option<String>,
}

/// Who started a task, as far as the line that announced it can say. Hook and roll-call evidence
/// carries none: they prove a task alive, not whose it is.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Origin {
    /// The root turn (main-chain prompt uuid) whose chain holds the start line.
    pub turn: Option<String>,
    /// The subagent (agent id) that wrote the start line, when it was a subagent's own transcript.
    pub parent: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    Start { ns: Ns, id: String, class: Class, at: f64, expires_at: Option<f64>, source: Source, origin: Origin },
    End { ns: Ns, id: String, at: f64, reason: EndReason, source: Source },
    Census { at: f64, tasks: Vec<CensusTask> },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Entry {
    class: Class,
    source: Source,
    started_at: f64,
    expires_at: Option<f64>,
    activation: u32,
    ended: Option<(f64, EndReason)>,
    origin_turn: Option<String>,
    /// The subagent task that started this one; only set when that subagent was already in the roster.
    parent: Option<TaskKey>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Presence {
    None,
    Present,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TaskView {
    pub key: TaskKey,
    pub class: Class,
    pub source: Source,
    pub started_at: f64,
    pub activation: u32,
    /// Past its `expires_at` with no end seen: may be alive, may not.
    pub expired: bool,
    pub origin_turn: Option<String>,
    pub parent: Option<TaskKey>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Report {
    pub presence: Presence,
    /// Only when the roster can stand behind a number; `Some(0)` pairs with `Presence::None`.
    pub count: Option<u32>,
    pub tasks: Vec<TaskView>,
    pub as_of: f64,
}

impl Report {
    pub fn unknown(now: f64) -> Report {
        Report { presence: Presence::Unknown, count: None, tasks: vec![], as_of: now }
    }
}

#[derive(Default, Serialize, Deserialize)]
pub struct Roster {
    generation: u64,
    #[serde(with = "entry_pairs")]
    entries: BTreeMap<TaskKey, Entry>,
    census_at: Option<f64>,
    /// Tasks the last roll call counted without naming.
    unnamed: u32,
    /// Count-only roll call and an end that cannot be told from its unnamed tasks.
    gap: bool,
    /// Ends seen for tasks whose start has not shown up (a missed start, or a start line that
    /// arrives after its own end, which a script that exits at once produces).
    unmatched: BTreeSet<TaskKey>,
}

impl Roster {
    /// Apply one event stamped for `generation`. An older generation is dropped; a newer one
    /// empties the roster first.
    pub fn observe(&mut self, generation: u64, event: &Event) {
        if generation < self.generation {
            return;
        }
        if generation > self.generation {
            *self = Roster { generation, ..Roster::default() };
        }
        let key = |ns: Ns, id: &String| TaskKey { ns, generation, id: id.clone() };
        match event {
            Event::Start { ns, id, class, at, expires_at, source, origin } => {
                let superseded = self.census_at.is_some_and(|c| *at <= c);
                // A parent only counts once its own subagent task is in the roster (live or over); a
                // task a subagent started without us seeing the subagent has no parent to point at.
                let parent = origin.parent.as_ref().map(|a| key(Ns::Agent, a)).filter(|k| self.entries.contains_key(k));
                // A task started inside a subagent belongs to the turn that subagent was started in.
                let origin_turn = origin.turn.clone().or_else(|| parent.as_ref().and_then(|p| self.entries[p].origin_turn.clone()));
                let fresh = Entry {
                    origin_turn,
                    parent,
                    class: *class,
                    source: *source,
                    started_at: *at,
                    expires_at: *expires_at,
                    activation: 1,
                    // Started before the roll call and not named by it: already over (or, for a
                    // count-only roll call, inside its unnamed bucket).
                    ended: superseded.then_some((*at, EndReason::Superseded)),
                };
                self.unmatched.remove(&key(*ns, id));
                match self.entries.get_mut(&key(*ns, id)) {
                    // A hook start usually comes first and says nothing of origin; the transcript's fills it in.
                    Some(e) if e.ended.is_none() => {
                        e.expires_at = e.expires_at.or(*expires_at);
                        e.origin_turn = e.origin_turn.take().or(fresh.origin_turn);
                        e.parent = e.parent.take().or(fresh.parent);
                    }
                    // Same id again, after its end: a new activation. A start stamped no later than
                    // the end is the old one arriving late.
                    // A subagent's own transcript records a task that exited at once a moment AFTER the
                    // notice that it ended (real: 2 ms), so a start it wrote gets a second of grace.
                    Some(e) if e.ended.is_some_and(|(t_end, _)| *at > t_end + if origin.parent.is_some() { 1.0 } else { 0.0 }) => {
                        *e = Entry { activation: e.activation + 1, ..fresh };
                    }
                    Some(_) => {}
                    None => {
                        self.entries.insert(key(*ns, id), fresh);
                    }
                }
            }
            Event::End { ns, id, at, reason, source } => match self.entries.get_mut(&key(*ns, id)) {
                // Only subagent ids come back (a resume reuses the id and writes no new start line),
                // so an end stamped before this activation began is the previous one's, arriving late
                // (a replay after a self-update reads the old end after the roll call that revived it).
                Some(e) if e.ended.is_none() && *ns == Ns::Agent && *at < e.started_at => {}
                Some(e) if e.ended.is_none() => e.ended = Some((*at, *reason)),
                // Already over. If a count-only roll call retired it, the end may belong to one of
                // its unnamed tasks, which can no longer be told apart.
                Some(e) => self.gap |= matches!(e.ended, Some((_, EndReason::Superseded))) && self.unnamed > 0,
                None => {
                    // An end for a task never seen: a start was missed. Remember it as over so a
                    // late start does not revive it.
                    self.entries.insert(
                        key(*ns, id),
                        Entry { class: Class::Other, source: Source::Hook, started_at: 0.0, expires_at: None, activation: 1, ended: Some((*at, *reason)), origin_turn: None, parent: None },
                    );
                    // Claude Code stops internal subagents whose start it never announced (one after
                    // every turn end), so a hook-sourced subagent stop for a stranger says nothing
                    // about what this window has alive. Any other stranger might be an unnamed task.
                    if !(*ns == Ns::Agent && *source == Source::Hook) {
                        self.unmatched.insert(key(*ns, id));
                    }
                    self.gap |= self.unnamed > 0;
                }
            },
            Event::Census { at, tasks } => self.apply_census(generation, *at, tasks),
        }
    }

    fn apply_census(&mut self, generation: u64, at: f64, tasks: &[CensusTask]) {
        let named: Vec<TaskKey> = tasks
            .iter()
            .filter_map(|t| t.id.as_ref().map(|id| TaskKey { ns: t.class.ns(), generation, id: id.clone() }))
            .collect();
        for (k, e) in self.entries.iter_mut() {
            if e.ended.is_none() && e.started_at <= at && !named.contains(k) {
                e.ended = Some((at, EndReason::Superseded));
            }
        }
        for t in tasks {
            let Some(id) = &t.id else { continue };
            let key = TaskKey { ns: t.class.ns(), generation, id: id.clone() };
            match self.entries.get_mut(&key) {
                Some(e) if e.ended.is_none() => {}
                // Ended before this roll call but listed in it: the roll call is newer.
                Some(e) if e.ended.is_some_and(|(t_end, _)| t_end <= at) => {
                    e.activation += 1;
                    e.ended = None;
                    e.started_at = at;
                    e.source = Source::Census;
                    // A roll call proves it is alive, not who started this activation.
                    (e.origin_turn, e.parent) = (None, None);
                }
                Some(_) => {}
                None => {
                    self.entries.insert(
                        key,
                        Entry { class: t.class, source: Source::Census, started_at: at, expires_at: None, activation: 1, ended: None, origin_turn: None, parent: None },
                    );
                }
            }
        }
        self.unnamed = tasks.iter().filter(|t| t.id.is_none()).count() as u32;
        self.census_at = Some(at);
        self.gap = false;
        self.unmatched.clear();
    }

    pub fn report(&self, generation: u64, now: f64) -> Report {
        if generation != self.generation {
            return Report::unknown(now);
        }
        let live: Vec<TaskView> = self
            .entries
            .iter()
            .filter(|(_, e)| e.ended.is_none())
            .map(|(k, e)| TaskView {
                key: k.clone(),
                class: e.class,
                source: e.source,
                started_at: e.started_at,
                activation: e.activation,
                expired: e.expires_at.is_some_and(|x| x <= now),
                origin_turn: e.origin_turn.clone(),
                parent: e.parent.clone(),
            })
            .collect();
        let fresh = live.iter().filter(|t| !t.expired).count() as u32;
        let known = self.census_at.is_some() && !self.gap && self.unmatched.is_empty() && fresh as usize == live.len();
        let alive = fresh > 0 || (self.unnamed > 0 && !self.gap);
        let presence = if alive {
            Presence::Present
        } else if known {
            Presence::None
        } else {
            Presence::Unknown
        };
        Report { presence, count: known.then_some(fresh + self.unnamed), tasks: live, as_of: now }
    }
}

mod entry_pairs {
    use super::{TaskKey, Entry};
    use serde::{Serialize, Deserialize, Serializer, Deserializer};
    use std::collections::BTreeMap;
    pub fn serialize<S: Serializer>(map: &BTreeMap<TaskKey, Entry>, s: S) -> Result<S::Ok, S::Error> {
        map.iter().collect::<Vec<_>>().serialize(s)
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<BTreeMap<TaskKey, Entry>, D::Error> {
        let pairs = Vec::<(TaskKey, Entry)>::deserialize(d)?;
        let n = pairs.len(); let map: BTreeMap<_, _> = pairs.into_iter().collect();
        if map.len() != n { return Err(serde::de::Error::custom("duplicate task key")); } Ok(map)
    }
}
