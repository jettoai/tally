//! Codex update exclusion for the macOS launcher.
use std::sync::{Arc, Mutex};

/// Holding this ticket only delays other launches. Codex alone records hook trust.
#[derive(uniffi::Object)]
pub struct FfiCodexHookReview(Mutex<Option<std::fs::File>>);

#[uniffi::export]
impl FfiCodexHookReview {
    pub fn finish(&self) {
        if let Ok(mut slot) = self.0.lock() {
            slot.take();
        }
    }
}

#[uniffi::export]
pub fn codex_hook_review(
    binary: String,
    home: String,
    cwd: String,
    root: String,
) -> Option<Arc<FfiCodexHookReview>> {
    let file = tally_core::codex_review::coordinate(
        binary.as_ref(),
        home.as_ref(),
        cwd.as_ref(),
        root.as_ref(),
    )?;
    Some(Arc::new(FfiCodexHookReview(Mutex::new(Some(file)))))
}

#[uniffi::export]
pub fn codex_register_launch(directory: String) -> bool {
    #[cfg(target_os = "macos")]
    return tally_sys::codex_update::register_launch(directory.as_ref(), std::process::id())
        .is_ok();
    #[cfg(not(target_os = "macos"))]
    {
        let _ = directory;
        false
    }
}

#[uniffi::export]
pub fn codex_install_in_use(executable: String, directory: String) -> bool {
    #[cfg(target_os = "macos")]
    return tally_sys::codex_update::in_use(executable.as_ref(), directory.as_ref());
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (executable, directory);
        true
    }
}
