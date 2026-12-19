//! Whether something planned earlier may still be done now. A request (a switch, a handoff) or a cap is
//! planned against one conversation at one identity revision; by the time the child would be stopped
//! the window may have been cleared into another conversation, the request replaced, the cap lifted.
//! The answer is asked again right before anything is touched, and it never says "go" for a plan made
//! against a conversation the window is no longer in.

use serde::{Deserialize, Serialize};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Request,
    Cap,
    /// An empty window (`tally session clear` moving the window): it carries no conversation.
    Fresh,
}

/// What was planned.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Intent {
    pub kind: Kind,
    /// The conversation it was planned for.
    pub id: String,
    /// The binding revision it was planned at.
    pub revision: u64,
    /// Which request this is; a newer one makes it a different number.
    pub token: u64,
}

/// What is true now.
pub struct World<'a> {
    pub bound: Option<&'a str>,
    pub blocked: bool,
    pub revision: u64,
    /// The newest request's token.
    pub latest_token: u64,
    /// The wall a cap plan was made for is still up.
    pub cap_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// Same conversation, same revision, nothing in doubt: it may be done.
    Apply,
    /// The identity is in doubt; keep the child, the plan and the request, look again next tick.
    Wait,
    /// The same conversation, confirmed again since the plan: plan again, do not reuse this one.
    Replan,
    /// Never to be done (superseded, cancelled, lifted, or planned for another conversation).
    Cancel(&'static str),
}

pub fn judge(i: &Intent, w: &World) -> Verdict {
    // an empty window carries no conversation: nothing about who the window is in, nor which request is the
    // newest, can stop it (it was answered "moved" already)
    if i.kind == Kind::Fresh {
        return Verdict::Apply;
    }
    if i.token != w.latest_token {
        return Verdict::Cancel("superseded");
    }
    if i.kind == Kind::Cap && !w.cap_active {
        return Verdict::Cancel("cap_recovered");
    }
    match w.bound {
        _ if w.blocked => Verdict::Wait,
        None => Verdict::Wait,
        Some(id) if id != i.id => Verdict::Cancel("conversation_changed"),
        Some(_) if w.revision != i.revision => Verdict::Replan,
        Some(_) => Verdict::Apply,
    }
}

/// What was asked, and about which conversation. A request is about the conversation the window was bound to
/// when it first showed up; one that showed up while the window was in doubt, or before it was ever bound, is
/// about whatever the window turns out to be in. (Plan 6.1: a request made for X is never applied to the Y the
/// window cleared into.) Each slot (switch, model) is tracked by the epoch of the request on file, so a
/// request that replaced the one noted is a new request with its own conversation.
#[derive(Default, Serialize, Deserialize)]
pub struct Asked {
    slots: [Slot; 2],
}

#[derive(Default, Serialize, Deserialize)]
struct Slot {
    /// The epoch of the request noted last (None: nothing on file).
    epoch: Option<u64>,
    /// None: it stays, whatever the window moves to.
    about: Option<String>,
}

/// What a change of conversation takes away. A request is named by its slot's epoch, never by "the one on
/// file": the caller removes a slot only while it still holds that epoch, because a request written after the
/// last look is not the one that was judged (it is looked at on the next note).
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Voided {
    /// The epoch of the switch request to remove.
    pub switch: Option<u64>,
    /// The epoch of the model request to remove.
    pub model: Option<u64>,
    /// The wall that was seen in the conversation the window left.
    pub cap: bool,
}

impl Voided {
    /// `self` taken earlier and not yet applied, `newer` just now: the newer epoch of a slot is the request
    /// that stands there.
    pub fn merge(self, newer: Voided) -> Voided {
        Voided { switch: newer.switch.or(self.switch), model: newer.model.or(self.model), cap: self.cap || newer.cap }
    }
}

impl Asked {
    /// The epochs of the switch and model requests on file, with the conversation the window is bound to right
    /// now (None while it is in doubt).
    pub fn note(&mut self, epochs: [Option<u64>; 2], bound: Option<&str>) {
        for (slot, epoch) in self.slots.iter_mut().zip(epochs) {
            if slot.epoch != epoch {
                *slot = Slot { epoch, about: epoch.and(bound.map(String::from)) };
            }
        }
    }

    /// The window is bound to `entering`, having been bound to `left` before (None: never). A request about
    /// another conversation is void, and so is a wall seen in the one the window left; each is taken once.
    pub fn bound_to(&mut self, left: Option<&str>, entering: &str) -> Voided {
        let mut gone = [None; 2];
        for (slot, gone) in self.slots.iter_mut().zip(&mut gone) {
            if slot.about.as_deref().is_some_and(|a| a != entering) {
                *gone = slot.epoch;
                slot.about = None;
            }
        }
        Voided { switch: gone[0], model: gone[1], cap: left.is_some_and(|l| l != entering) }
    }

    /// The window is leaving the conversation it is in for an empty one (`tally session clear` moving it): every
    /// request noted so far was asked in the window that is about to end, whether it was about a conversation or
    /// still waiting to learn which (the window was in doubt). Only what a later note names is about the new window.
    pub fn leave(&mut self) -> Voided {
        let mut gone = [None; 2];
        for (slot, gone) in self.slots.iter_mut().zip(&mut gone) {
            *gone = slot.epoch;
            slot.about = None;
        }
        Voided { switch: gone[0], model: gone[1], cap: false }
    }
}
