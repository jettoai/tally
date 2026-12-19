//! Live transfer of the per-window state judge.
use crate::uniffi_claudestate::{ClaudeWindow, Inner};
use std::sync::{Arc, Mutex};

#[uniffi::export]
impl ClaudeWindow {
    pub fn snapshot_live(&self) -> Option<Vec<u8>> {
        serde_json::to_vec(&*self.inner.lock().ok()?).ok()
    }
}

#[uniffi::export]
pub fn claude_window_validate_live(bytes: Vec<u8>) -> bool {
    serde_json::from_slice::<Inner>(&bytes).is_ok()
}

#[uniffi::export]
pub fn claude_window_restore_live(bytes: Vec<u8>) -> Option<Arc<ClaudeWindow>> {
    serde_json::from_slice::<Inner>(&bytes).ok().map(|inner| Arc::new(ClaudeWindow { inner: Mutex::new(inner) }))
}

#[cfg(test)]
mod live_transfer_tests {
    use super::*;
    use claude_state as cs;
    #[test]
    fn live_snapshot_round_trip_and_corruption_are_explicit() {
        let original = ClaudeWindow::new();
        original.inner.lock().unwrap().roster.observe(1, &cs::Event::Start {
            ns: cs::Ns::Agent, id: "subagent".into(), class: cs::Class::Subagent,
            at: 42.0, expires_at: None, source: cs::Source::Hook, origin: cs::Origin::default(),
        });
        let snapshot = original.snapshot_live().unwrap();
        assert!(claude_window_validate_live(snapshot.clone()));
        let restored = claude_window_restore_live(snapshot.clone()).unwrap();
        assert_eq!(restored.snapshot_live().unwrap(), snapshot);
        assert!(!claude_window_validate_live(b"not json".to_vec()));
        assert!(claude_window_restore_live(b"not json".to_vec()).is_none());
    }
}
