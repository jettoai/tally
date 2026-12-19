//! UniFFI surface of the conversation pin store (rust/crates/core/src/accounts/conversation_pin.rs):
//! Swift hands over the directory and what the snapshot and the disk say; the keeping, the
//! comparison of who the account is, and the verdict are made there.
use std::path::Path;
use tally_core::accounts::conversation_pin as cp;

#[derive(uniffi::Record)]
pub struct FfiConversationPin {
    /// `none`, `found` or `unreadable` (a file is there and cannot be used).
    pub status: String,
    pub account: String,
    pub revision: u64,
}

/// The pin of this conversation in this directory, if one was kept.
#[uniffi::export]
pub fn conversation_pin_load(dir: String, provider: String, cwd: String, conversation: String) -> FfiConversationPin {
    let (status, account, revision) = match cp::lookup(Path::new(&dir), &provider, &cwd, &conversation) {
        cp::Lookup::Absent => ("none", String::new(), 0),
        cp::Lookup::Found(p) => ("found", p.account, p.revision),
        cp::Lookup::Unreadable => ("unreadable", String::new(), 0),
    };
    FfiConversationPin { status: status.into(), account, revision }
}

/// Keep `account` as the conversation's pin, durably. Empty when it is kept, otherwise why not.
#[uniffi::export]
pub fn conversation_pin_save(dir: String, provider: String, cwd: String, conversation: String, account: String, state_file: Option<String>, request: String) -> String {
    match cp::save(Path::new(&dir), &provider, &cwd, &conversation, &account, state_file.as_deref().map(Path::new), &request) {
        Ok(_) => String::new(),
        Err(e) => e.0,
    }
}

/// Drop the conversation's pin. Empty when it is gone (or was never there), otherwise why not.
#[uniffi::export]
pub fn conversation_pin_clear(dir: String, provider: String, cwd: String, conversation: String) -> String {
    match cp::clear(Path::new(&dir), &provider, &cwd, &conversation) {
        Ok(_) => String::new(),
        Err(e) => e.0,
    }
}

/// Whether a kept pin already holds this switch request.
#[uniffi::export]
pub fn conversation_pin_has_request(dir: String, provider: String, cwd: String, request: String) -> bool {
    cp::has_request(Path::new(&dir), &provider, &cwd, &request)
}

/// `none` (no pin), `use`, `gone`, `displaced`, `signed_out` or `unlisted`; a pin that can never
/// apply again (`gone`, `displaced`) is deleted here.
#[uniffi::export]
pub fn conversation_pin_judge(dir: String, provider: String, cwd: String, conversation: String, in_snapshot: bool, home_on_disk: bool, signed_out: bool, state_file: Option<String>) -> String {
    let Some(pin) = cp::load(Path::new(&dir), &provider, &cwd, &conversation) else { return "none".into() };
    let listing = cp::Listing { in_snapshot, home_on_disk, signed_out, state_file: state_file.as_deref().map(Path::new) };
    match cp::judge(Path::new(&dir), &pin, &listing) {
        cp::Verdict::Use => "use",
        cp::Verdict::Gone => "gone",
        cp::Verdict::Displaced => "displaced",
        cp::Verdict::SignedOut => "signed_out",
        cp::Verdict::Unlisted => "unlisted",
    }
    .into()
}

/// A whole pin, as the pre-move write read it (what `withdraw` puts back).
#[derive(uniffi::Record)]
pub struct FfiPinCopy {
    pub version: u32,
    pub provider: String,
    pub cwd: String,
    pub conversation: String,
    pub account: String,
    pub identity_uuid: Option<String>,
    pub identity_email: Option<String>,
    pub revision: u64,
    pub requests: Vec<String>,
    pub updated_ms: u64,
}

impl From<cp::Pin> for FfiPinCopy {
    fn from(p: cp::Pin) -> Self {
        Self { version: p.version, provider: p.provider, cwd: p.cwd, conversation: p.conversation, account: p.account, identity_uuid: p.identity_uuid, identity_email: p.identity_email, revision: p.revision, requests: p.requests, updated_ms: p.updated_ms }
    }
}

impl From<FfiPinCopy> for cp::Pin {
    fn from(p: FfiPinCopy) -> Self {
        Self { version: p.version, provider: p.provider, cwd: p.cwd, conversation: p.conversation, account: p.account, identity_uuid: p.identity_uuid, identity_email: p.identity_email, revision: p.revision, requests: p.requests, updated_ms: p.updated_ms }
    }
}

/// What a pre-move pin write left behind; handed back to `conversation_pin_withdraw_if_not_carried`.
#[derive(uniffi::Record)]
pub struct FfiHandoffPinWrite {
    pub provider: String,
    pub cwd: String,
    pub conversation: String,
    pub previous: Option<FfiPinCopy>,
    pub written_revision: u64,
    pub written_updated_ms: u64,
}

/// `write` is nil when nothing was written that could be taken back; `error` is empty unless the write failed.
#[derive(uniffi::Record)]
pub struct FfiHandoffSave {
    pub write: Option<FfiHandoffPinWrite>,
    pub error: String,
}

/// `conversation_pin_save` for a write the move may take back.
#[uniffi::export]
pub fn conversation_pin_save_for_handoff(dir: String, provider: String, cwd: String, conversation: String, account: String, state_file: Option<String>, request: String) -> FfiHandoffSave {
    match cp::save_for_handoff(Path::new(&dir), &provider, &cwd, &conversation, &account, state_file.as_deref().map(Path::new), &request) {
        Ok(w) => FfiHandoffSave {
            write: w.map(|w| FfiHandoffPinWrite { provider: w.provider, cwd: w.cwd, conversation: w.conversation, previous: w.previous.map(Into::into), written_revision: w.written_revision, written_updated_ms: w.written_updated_ms }),
            error: String::new(),
        },
        Err(e) => FfiHandoffSave { write: None, error: e.0 },
    }
}

/// Take back the pre-move write when the move carried another conversation (`after`, or an empty
/// window when `opened_other`) and the file is still that write. Empty when kept or taken back,
/// otherwise why not.
#[uniffi::export]
pub fn conversation_pin_withdraw_if_not_carried(dir: String, write: FfiHandoffPinWrite, after: Option<String>, opened_other: bool) -> String {
    let write = cp::HandoffPinWrite { provider: write.provider, cwd: write.cwd, conversation: write.conversation, previous: write.previous.map(Into::into), written_revision: write.written_revision, written_updated_ms: write.written_updated_ms };
    match cp::withdraw_if_not_carried(Path::new(&dir), &write, after.as_deref(), opened_other) {
        Ok(_) => String::new(),
        Err(e) => e.0,
    }
}
