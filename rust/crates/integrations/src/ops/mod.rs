//! Removal operations, one module per component. Each takes explicit paths and reads no ambient
//! state; the byte parity of every one against its Swift original is tests/run-rmparity-tests.sh.
pub mod claude_state;
pub mod cli_link;
pub mod codex_hooks;
pub mod completion;
pub mod harness_io;
pub mod harness_tools;
pub mod owned_files;
pub mod pass_over_files;
pub mod prompt_commands;
pub mod settings_hooks;
pub mod shim_zshenv;
pub mod skill_files;
pub mod status_line;
