//! Runs in a short-lived delivery process, never on the supervisor's poll loop.
use std::{collections::HashMap, path::Path};

#[uniffi::export]
pub fn automation_deliver(home: String, kind: String, fields: HashMap<String, String>) -> bool {
    tally_session_send::automation::dispatch_checked(
        Path::new(&home),
        &kind,
        fields.into_iter().collect(),
    )
    .is_ok()
}
