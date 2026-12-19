//! UniFFI surface of `session-send::control`: which window `tally switch`, `tally model`, a Codex hand-off and
//! `tally interrupt` act on, and the refusal that says none. Swift reads the evidence and prints what comes back.
use crate::uniffi_sendpreflight::FfiSendRefusal;
use tally_session_send::control as ctl;

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiControlVerb {
    Switch,
    Model,
}

#[derive(uniffi::Enum, Clone, PartialEq, Eq, Debug)]
pub enum FfiSessionLookup {
    Session { key: String },
    Nobody,
    Ambiguous { pids: Vec<String> },
}

impl From<ctl::Lookup> for FfiSessionLookup {
    fn from(l: ctl::Lookup) -> Self {
        match l {
            ctl::Lookup::Session(key) => FfiSessionLookup::Session { key },
            ctl::Lookup::Nobody => FfiSessionLookup::Nobody,
            ctl::Lookup::Ambiguous(pids) => FfiSessionLookup::Ambiguous { pids },
        }
    }
}

/// The session a marker and the supervisors in a directory name.
#[uniffi::export]
pub fn send_session_lookup(marker: Option<String>, here: Vec<String>) -> FfiSessionLookup {
    ctl::lookup(marker.as_deref(), &here).into()
}

/// The supervisor a control verb acts on, or the refusal that says why none.
#[derive(uniffi::Enum)]
pub enum FfiControlTarget {
    Named { key: String },
    Refused { refusal: FfiSendRefusal },
}

#[uniffi::export]
pub fn send_control_session(verb: FfiControlVerb, marker: Option<String>, here: Vec<String>) -> FfiControlTarget {
    send_control_session_from(verb, marker, here, None)
}

/// Where a prompt came from and the marker it carried that the lookup dropped (`ctl::RefusalOrigin`).
#[derive(uniffi::Record)]
pub struct FfiRefusalOrigin {
    pub prompt_cwd: String,
    pub marker: String,
    pub marker_cwd: Option<String>,
    pub arguments: Vec<String>,
}

/// `send_control_session`, where a refusal for nobody can say which supervisor the dropped marker named.
#[uniffi::export]
pub fn send_control_session_from(
    verb: FfiControlVerb, marker: Option<String>, here: Vec<String>, origin: Option<FfiRefusalOrigin>,
) -> FfiControlTarget {
    let verb = match verb {
        FfiControlVerb::Switch => ctl::ControlVerb::Switch,
        FfiControlVerb::Model => ctl::ControlVerb::Model,
    };
    let origin = origin.map(|o| ctl::RefusalOrigin {
        prompt_cwd: o.prompt_cwd,
        marker: o.marker,
        marker_cwd: o.marker_cwd,
        arguments: o.arguments,
    });
    match ctl::session_from(verb, &ctl::lookup(marker.as_deref(), &here), origin.as_ref()) {
        Ok(key) => FfiControlTarget::Named { key },
        Err(r) => FfiControlTarget::Refused { refusal: r.into() },
    }
}

#[derive(uniffi::Enum)]
pub enum FfiCodexAddress {
    Codex { key: String },
    NotCodex,
    Refused { refusal: FfiSendRefusal },
}

/// What `tally account` addressed, from the owner Swift found and the provider that owner published.
#[uniffi::export]
pub fn send_codex_handoff_address(explicit: bool, owner: Option<String>, provider: Option<String>) -> FfiCodexAddress {
    match ctl::codex_handoff(explicit, owner.as_deref(), provider.as_deref()) {
        ctl::CodexAddress::Codex(key) => FfiCodexAddress::Codex { key },
        ctl::CodexAddress::NotCodex => FfiCodexAddress::NotCodex,
        ctl::CodexAddress::Refused(r) => FfiCodexAddress::Refused { refusal: r.into() },
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiInterruptGap {
    NoWindow,
    NoPin,
}

/// Why `tally interrupt` has no window to press in, though the resolver raised no refusal of its own.
#[uniffi::export]
pub fn send_interrupt_gap(address: String, gap: FfiInterruptGap) -> FfiSendRefusal {
    let gap = match gap {
        FfiInterruptGap::NoWindow => ctl::InterruptGap::NoWindow,
        FfiInterruptGap::NoPin => ctl::InterruptGap::NoPin,
    };
    ctl::interrupt_gap(&address, gap).into()
}
