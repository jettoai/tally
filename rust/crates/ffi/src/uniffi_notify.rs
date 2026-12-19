//! UniFFI surface of the wait-notification decision (session-send/src/notify.rs). Swift hands over the
//! spool path and the clock; what is worth a notification, and when it is taken back, is decided there.
use std::sync::{Arc, Mutex, PoisonError};

use tally_session_send::notify as n;

#[derive(uniffi::Enum)]
pub enum FfiNotifyAction {
    Post { id: String, kind: String, project: Option<String>, directory: Option<String>, child_pid: Option<u32> },
    Withdraw { id: String },
}

#[derive(uniffi::Object)]
pub struct SessionWaitNotifier {
    inner: Mutex<n::Notifier>,
}

#[uniffi::export]
impl SessionWaitNotifier {
    #[uniffi::constructor]
    pub fn new(now_ms: i64) -> Arc<Self> {
        Arc::new(Self { inner: Mutex::new(n::Notifier::new(now_ms).with_start(crate::uniffi_sendpreflight::process_start)) })
    }

    /// What to post and withdraw since the last call. An unreadable spool answers nothing.
    pub fn poll(&self, spool_path: String, now_ms: i64, hold_ms: i64) -> Vec<FfiNotifyAction> {
        let got = self.inner.lock().unwrap_or_else(PoisonError::into_inner).poll(std::path::Path::new(&spool_path), now_ms, hold_ms);
        got.unwrap_or_default()
            .into_iter()
            .map(|a| match a {
                n::Action::Post { id, kind, project, directory, child_pid } => FfiNotifyAction::Post { id, kind, project, directory, child_pid },
                n::Action::Withdraw { id } => FfiNotifyAction::Withdraw { id },
            })
            .collect()
    }
}

/// How long a confirmed dialog must stand before it is announced.
#[uniffi::export]
pub fn notify_default_hold_ms() -> i64 {
    n::DEFAULT_HOLD_MS
}
