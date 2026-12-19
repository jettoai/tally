//! Codex update exclusion for the macOS launcher.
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
