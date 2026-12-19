//! Which conversation a supervised Claude is in NOW, from what the child itself said: SessionStart
//! reports (one per start, resume, clear, compact or fork) and the status line's own report. Pure state;
//! the caller reads the socket and the disk and hands the facts in.
//!
//! Two rules decide everything here. A conversation is adopted only when its file is verified, and a
//! sign that the window MAY have moved (a clear, a resume, a fork, a compact of another id, a lost
//! report, two channels that disagree) masks the old one at once and holds until something verified
//! says where it is. Nothing is settled by which report arrived last, by a time, or by preferring one
//! channel: the order of reports of the SAME channel only decides which of them is old.

use serde::{Deserialize, Serialize};
use super::transcript::FileState;

pub type Ident = (u64, u64);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Source {
    Startup,
    Resume,
    Clear,
    Compact,
    Fork,
    Unknown,
}

impl Source {
    pub fn parse(s: &str) -> Source {
        match s {
            "startup" => Source::Startup,
            "resume" => Source::Resume,
            "clear" => Source::Clear,
            "compact" => Source::Compact,
            "fork" => Source::Fork,
            _ => Source::Unknown,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Evidence {
    SessionStart,
    Statusline,
}

impl Evidence {
    /// The word `identity::permits` knows.
    pub fn word(self) -> &'static str {
        match self {
            Evidence::SessionStart => "session_start",
            Evidence::Statusline => "statusline",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum HoldReason {
    /// The window moved (or may have) and the new conversation is not verified yet.
    Transition,
    /// Two verified channels name different conversations or files.
    Conflict,
    /// A fork or a compact of another id: the foreground may or may not have moved.
    Ambiguous,
    /// A report was lost: the old binding is not trusted until a later one confirms.
    Lost,
    /// The bound file is gone, replaced or no longer a transcript.
    Replaced,
    UnknownSource,
}

impl HoldReason {
    pub fn word(self) -> &'static str {
        match self {
            HoldReason::Transition => "transition",
            HoldReason::Conflict => "conflict",
            HoldReason::Ambiguous => "ambiguous",
            HoldReason::Lost => "lost",
            HoldReason::Replaced => "replaced",
            HoldReason::UnknownSource => "unknown_source",
        }
    }
}

/// A conversation a channel names: its file, and the file's identity once it is verified.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Claim {
    pub id: String,
    pub path: String,
    pub ident: Option<Ident>,
}

impl Claim {
    pub fn new(id: &str, path: &str, file: &FileState) -> Claim {
        Claim { id: id.into(), path: path.into(), ident: ident_of(file) }
    }
}

fn ident_of(file: &FileState) -> Option<Ident> {
    match file {
        FileState::Readable { dev, ino } => Some((*dev, *ino)),
        _ => None,
    }
}

/// Two claims that cannot both be the window's conversation.
fn clash(a: &Claim, b: &Claim) -> bool {
    a.id != b.id || a.path != b.path || (a.ident.is_some() && b.ident.is_some() && a.ident != b.ident)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Bound {
    pub id: String,
    pub path: String,
    pub ident: Ident,
    pub evidence: Evidence,
}

impl Bound {
    fn claim(&self) -> Claim {
        Claim { id: self.id.clone(), path: self.path.clone(), ident: Some(self.ident) }
    }
}

/// One SessionStart report of this spawn's own child.
pub struct Report {
    /// Arrival order on the channel; a report older than one already taken is dropped.
    pub seq: u64,
    pub source: Source,
    pub claim: Claim,
    /// The id, path, cwd and home checks passed and the file is not something that is never a transcript.
    pub valid: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Adoption {
    NoChange,
    Hold { reason: HoldReason, revision: u64 },
    Bind { id: String, path: String, evidence: Evidence, revision: u64 },
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
enum View {
    #[default]
    Nothing,
    Held,
    Bound(String, Ident),
}

#[derive(Default, Serialize, Deserialize)]
pub struct Binding {
    revision: u64,
    last_seq: Option<u64>,
    bound: Option<Bound>,
    hold: Option<HoldReason>,
    /// The newest SessionStart claim not adopted yet (its file is not verified, or a channel disagrees).
    pend: Option<Claim>,
    sl: Option<Claim>,
    /// Ids a later report moved the window away from: the status line saying one of them again is the
    /// old sidecar still on disk, not a new report.
    stale: Vec<String>,
    /// What the status line said when a fork or a compact of another id made the foreground doubtful
    /// (the sidecar is only rewritten when its content changes, so the same reading again is not a
    /// report made after the doubt began).
    sl_at_doubt: Option<Option<Claim>>,
    /// The status line has said something else than `sl_at_doubt` since: a reading written after it.
    sl_moved: bool,
    said: View,
}

impl Binding {
    pub fn new() -> Binding {
        Binding::default()
    }

    fn view(&self) -> View {
        match (&self.hold, &self.bound) {
            (Some(_), _) => View::Held,
            (None, Some(b)) => View::Bound(b.id.clone(), b.ident),
            (None, None) => View::Nothing,
        }
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The window may be in another conversation than the last one verified, and nobody has confirmed which.
    pub fn blocked(&self) -> bool {
        self.hold.is_some() || self.pend.is_some()
    }

    /// The verified conversation, None while held.
    pub fn bound(&self) -> Option<&Bound> {
        self.bound.as_ref().filter(|_| self.hold.is_none())
    }

    fn revoke(&mut self, why: HoldReason) {
        if let Some(b) = self.bound.take() {
            if self.sl.as_ref().is_some_and(|s| s.id == b.id) {
                self.sl = None;
            }
            if !self.stale.contains(&b.id) {
                self.stale.push(b.id);
            }
        }
        self.hold = Some(why);
    }

    /// The foreground may be elsewhere (a fork, or a compact of another id): hold, and remember what
    /// the status line said right now, so only a reading that differs from it afterwards can end the doubt.
    fn doubt(&mut self) {
        self.hold = Some(HoldReason::Ambiguous);
        self.sl_at_doubt = Some(self.sl.clone());
        self.sl_moved = false;
    }

    /// The status line's reading for deciding an Ambiguous hold: none while it is still the one that
    /// stood when the doubt began.
    fn reading(&self) -> Option<Claim> {
        if self.hold == Some(HoldReason::Ambiguous) && self.sl_at_doubt.is_some() && !self.sl_moved {
            return None;
        }
        self.sl.clone()
    }

    fn adopt(&mut self, c: Claim, evidence: Evidence) {
        let Some(ident) = c.ident else { return };
        self.stale.retain(|s| s != &c.id);
        self.bound = Some(Bound { id: c.id, path: c.path, ident, evidence });
        self.hold = None;
        self.pend = None;
    }

    /// A SessionStart report of the current child.
    pub fn start(&mut self, r: Report) {
        if self.last_seq.is_some_and(|s| r.seq <= s) {
            return;
        }
        self.last_seq = Some(r.seq);
        let Report { source, claim, valid, .. } = r;
        if !valid || source == Source::Unknown {
            // it cannot name a conversation, but it says the window may have left the bound one, and
            // it is newer than the candidate an earlier report named: the window may be anywhere but
            // there, so that candidate is dropped and the window waits
            let superseded = self.pend.take().is_some();
            match (source, self.bound.is_some()) {
                (Source::Unknown, true) => self.hold = Some(HoldReason::UnknownSource),
                (Source::Compact, true) => self.doubt(),
                (Source::Unknown | Source::Compact | Source::Startup, false) => {}
                (_, true) => self.revoke(HoldReason::Transition),
                (_, false) => {
                    self.hold.get_or_insert(HoldReason::Transition);
                }
            }
            if superseded {
                self.hold.get_or_insert(HoldReason::Transition);
            }
            return;
        }
        self.stale.retain(|s| s != &claim.id);
        match self.bound.as_ref() {
            Some(b) if b.id == claim.id => {
                // the same conversation said again changes nothing; the same id in another file is a swap
                if claim.ident.is_some_and(|i| i != b.ident) {
                    self.revoke(HoldReason::Replaced);
                } else if self.hold == Some(HoldReason::Ambiguous) {
                    // a later report names the bound file again: the fork or compact was elsewhere, and
                    // whatever it named (a candidate of the doubt) is not where the window is
                    self.hold = None;
                    self.pend = None;
                }
            }
            Some(_) if matches!(source, Source::Clear | Source::Resume | Source::Startup) => {
                self.revoke(HoldReason::Transition);
                self.pend = Some(claim);
            }
            Some(_) => {
                // a fork or a compact of another id: only a status line reading made after this can say
                // the foreground moved (or did not)
                self.doubt();
                self.pend = Some(claim);
            }
            None => {
                self.pend = Some(claim);
                self.hold.get_or_insert(HoldReason::Transition);
            }
        }
    }

    /// What the status line says now (None: it says nothing). A claim for an id the window moved away
    /// from is the old sidecar and is not taken.
    pub fn statusline(&mut self, claim: Option<Claim>) {
        self.sl = claim.filter(|c| !self.stale.contains(&c.id));
        if self.sl_at_doubt.as_ref().is_some_and(|then| *then != self.sl) {
            self.sl_moved = true;
        }
    }

    /// Reports were dropped before anyone saw them.
    pub fn lost(&mut self) {
        self.pend = None;
        self.revoke(HoldReason::Lost);
    }

    /// Looks at the files again: a candidate's file may have appeared, the bound one may be gone.
    pub fn observe(&mut self, look: &dyn Fn(&Claim) -> FileState) {
        if self.bound.as_ref().is_some_and(|b| ident_of(&look(&b.claim())) != Some(b.ident)) {
            self.revoke(HoldReason::Replaced);
        }
        for slot in [&mut self.pend, &mut self.sl] {
            let Some(c) = slot.as_mut() else { continue };
            match look(c) {
                FileState::Bad(_) => *slot = None,
                file => c.ident = ident_of(&file),
            }
        }
    }

    fn reconcile(&mut self) {
        let sl = self.reading();
        if self.hold == Some(HoldReason::Ambiguous) {
            if let (Some(b), Some(s)) = (&self.bound, &sl) {
                if !clash(&b.claim(), s) {
                    // the status line still names the bound one: the fork or compact was elsewhere
                    self.hold = None;
                    self.pend = None;
                    return;
                }
            }
        }
        if let Some(p) = self.pend.clone() {
            if sl.as_ref().is_some_and(|s| clash(s, &p)) {
                self.hold = Some(HoldReason::Conflict);
            } else if p.ident.is_some() && !(self.hold == Some(HoldReason::Ambiguous) && sl.is_none()) {
                self.adopt(p, Evidence::SessionStart);
            }
            return;
        }
        match (self.bound.as_ref().map(Bound::claim), sl) {
            (Some(b), Some(s)) if clash(&b, &s) => self.hold = Some(HoldReason::Conflict),
            (Some(_), Some(_)) if matches!(self.hold, Some(HoldReason::Ambiguous | HoldReason::Conflict)) => self.hold = None,
            (None, Some(s)) if s.ident.is_some() => self.adopt(s, Evidence::Statusline),
            _ => {}
        }
    }

    /// Reaches the answer the facts given so far support, and says what changed since the last answer.
    pub fn settle(&mut self) -> Adoption {
        self.reconcile();
        let now = self.view();
        let changed = now != self.said;
        if changed {
            self.revision += 1;
            self.said = now;
        }
        match (&self.hold, &self.bound) {
            (Some(reason), _) => Adoption::Hold { reason: *reason, revision: self.revision },
            (None, Some(b)) if changed => Adoption::Bind { id: b.id.clone(), path: b.path.clone(), evidence: b.evidence, revision: self.revision },
            _ => Adoption::NoChange,
        }
    }
}
