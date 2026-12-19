//! UniFFI surface of the send to a Gemini window (rust/crates/session-send/src/gemini.rs): Swift
//! hands over the words after `gemini` and what it read of the supervisors; the whole send, its
//! words and its exit code come back from Rust.
use crate::uniffi_agent_census::{census_supervisors, FfiCensusSupervisor};
use tally_agent_census as ac;
use tally_agent_census::gemini_screen::{gate::OnDisk, send::Env, Herdr};
use tally_session_send::gemini;

#[derive(uniffi::Record)]
pub struct FfiGeminiSend {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// `args` are the words after `gemini`. The census is taken without reading any screen: the send reads
/// the one window it was asked about, and only that one.
#[uniffi::export]
pub fn gemini_send_run(args: Vec<String>, supervisors: Vec<FfiCensusSupervisor>, account_ids: Vec<String>, home: String, state_dir: String) -> FfiGeminiSend {
    let held: Vec<u32> = supervisors.iter().filter_map(|s| s.child_pid).collect();
    let census = ac::census_quiet(&census_supervisors(supervisors), &account_ids, &home);
    let (clock, sleep) = (std::time::Instant::now, std::thread::sleep);
    let env = Env { probe: &ac::proc::SysProbe, screens: &Herdr, typing: &Herdr, installed: &OnDisk, clock: &clock, sleep: &sleep };
    let r = gemini::run(&args, &census.agents, &held, std::path::Path::new(&state_dir), &env);
    FfiGeminiSend { exit_code: r.exit_code, stdout: r.stdout, stderr: r.stderr }
}
