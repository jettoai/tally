//! UniFFI surface of the account-removal grace period (rust/crates/core/src/accounts/pending_removal.rs).
//! The host holds the clock and the Trash call; every decision about what is hidden, undoable or due
//! is answered here.
use std::sync::Mutex;
use tally_core::accounts::pending_removal::PendingRemovals;

#[derive(uniffi::Object)]
pub struct FfiPendingRemovals(Mutex<PendingRemovals>);

#[uniffi::export]
impl FfiPendingRemovals {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self(Mutex::new(PendingRemovals::default())))
    }
    /// A ticket, or None when this account is already being removed.
    pub fn accept(&self, account_id: String, now_ms: u64, window_ms: u64) -> Option<u64> {
        self.0.lock().unwrap().accept(&account_id, now_ms, window_ms)
    }
    pub fn undo(&self, ticket: u64, now_ms: u64) -> bool {
        self.0.lock().unwrap().undo(ticket, now_ms)
    }
    pub fn due(&self, now_ms: u64) -> Vec<u64> {
        self.0.lock().unwrap().due(now_ms)
    }
    pub fn flush(&self) -> Vec<u64> {
        self.0.lock().unwrap().flush()
    }
    pub fn expire(&self, ticket: u64) -> bool {
        self.0.lock().unwrap().expire(ticket)
    }
    pub fn finish(&self, ticket: u64) -> Option<String> {
        self.0.lock().unwrap().finish(ticket)
    }
    pub fn is_hidden(&self, account_id: String) -> bool {
        self.0.lock().unwrap().is_hidden(&account_id)
    }
    pub fn remaining_ms(&self, ticket: u64, now_ms: u64) -> Option<u64> {
        self.0.lock().unwrap().remaining_ms(ticket, now_ms)
    }
}
