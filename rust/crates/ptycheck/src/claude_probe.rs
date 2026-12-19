//! Design 10.1: the zero-conversation probe. One real Claude Code is started once on a pty inside a
//! sandbox (`claude_sandbox`), through the real `LaunchIdentity::prepare` and the real `tally
//! claude-session-hook` of the given tally binary, with nothing typed at all (no prompt, no Enter, no
//! control key). The probe reads what the supervisor side of the channel received and prints it in the
//! redacted evidence format of the design; ids and paths are never printed, only whether they matched.
//! No transcript is made to appear: a file that is not there yet is reported as `pending`.

use crate::claude_sandbox::{plain, Opts, Sandbox};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tally_terminal_host::claude_start::peer::{comm, Stamp};
use tally_terminal_host::claude_start::transcript::{check, FileState};
use tally_terminal_host::claude_start::{LaunchIdentity, Prepare};

/// `tally-ptycheck claude-identity-probe <tally binary> <claude executable> startup`.
pub fn cli(tally: &str, claude: &str, source: &str) -> i32 {
    if source != "startup" {
        eprintln!("only the zero-input source `startup` can be probed without typing: {source}");
        return 2;
    }
    let tally = match std::fs::canonicalize(tally) {
        Ok(p) => p.display().to_string(),
        Err(e) => {
            eprintln!("tally binary: {e}");
            return 2;
        }
    };
    let s = match Sandbox::new("probe", claude) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("{e}");
            return 2;
        }
    };
    let me = Stamp::of(std::process::id()).expect("own stamp");
    let prepared = LaunchIdentity::prepare(Prepare { exe: &tally, supervisor: me.clone(), base: "/private/tmp".into(), max_between: 0, cwd: s.cwd.clone(), config_home: s.config.clone() }, &[]);
    let (identity, spawn) = match prepared {
        Ok(p) => p,
        Err(e) => {
            eprintln!("prepare: {e:?}");
            return 1;
        }
    };
    let opts = Opts { args: spawn.args.clone(), extra_env: spawn.env.iter().cloned().chain([("CLAUDE_CODE_NO_FLICKER".into(), "0".into())]).collect(), fake_key: false, ..Opts::default() };
    let mut kid = [s.start(&opts)];
    let child = Stamp::of(kid[0].pid as u32);
    if let Some(c) = &child {
        identity.attach(c.clone());
    }
    let mut got = vec![];
    s.watch(&mut kid, 40, 3, || {
        got.extend(identity.reports());
        !got.is_empty()
    });
    got.extend(identity.reports());
    let screen = plain(&kid[0].output);
    println!("claude={} child_stamp_read={} prompt_bytes_sent=0", Command::new(claude).arg("--version").stdin(Stdio::null()).output().map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default(), child.is_some());
    let Some(c) = got.first() else {
        println!("event=none\nstate=no_report\nrefusals={:?}\nforeign={}\nlost={}\nscreen_has_trust_prompt={}", identity.refusals(), identity.foreign(), identity.lost(), screen.contains("Accessing workspace"));
        s.end(kid.into_iter().next().unwrap());
        identity.close();
        return 1;
    };
    let t = check(&c.packet.session_id, &c.packet.transcript_path, &c.packet.cwd, &s.cwd, &s.config);
    let names: Vec<String> = c.chain.iter().map(|x| format!("{}({})", comm(x.pid), if x.pid == me.pid { "supervisor" } else { "" })).collect();
    let (out, err) = silent_bytes(&tally, &identity);
    println!("event={}\nsource={}\npeer_match=true\ngeneration_match=true\nid_path_match={}\ncwd_match={}\nhome_match={}", c.packet.event, c.packet.source, t.id_ok && t.path_ok, t.cwd_ok, t.path_ok);
    println!("file={}\nstate={}", match &t.file { FileState::Pending => "pending".to_string(), FileState::Readable { .. } => "readable".into(), FileState::Bad(w) => format!("bad:{w}") }, if matches!(t.file, FileState::Readable { .. }) && t.accepts() { "ready_to_verify" } else { "candidate" });
    println!("hook_stdout_bytes={out}\nhook_stderr_bytes={err}\nprompt_bytes_sent=0\nchain={}\nreports={}", names.join(" <- "), got.len());
    s.end(kid.into_iter().next().unwrap());
    identity.close();
    0
}

/// stdout and stderr bytes of the SAME hook command run by itself with a SessionStart input: what the
/// hook says to Claude Code. Measured outside Claude Code (its own pipes are not ours to read); the
/// socket it is told about is a dead path, so the run also covers the unreachable case.
fn silent_bytes(tally: &str, identity: &LaunchIdentity) -> (usize, usize) {
    let input = r#"{"session_id":"0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d","transcript_path":"/x/projects/p/0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d.jsonl","cwd":"/x","hook_event_name":"SessionStart","source":"startup"}"#;
    let mut total = (0, 0);
    for socket in [identity.socket().display().to_string(), "/private/tmp/tally-probe-dead/s".to_string()] {
        let mut child = Command::new(tally)
            .arg("claude-session-hook")
            .env("TALLY_CLAUDE_LAUNCH_NONCE", "not-the-nonce")
            .env("TALLY_CLAUDE_HOOK_SOCKET", socket)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("run the hook command");
        std::io::Write::write_all(child.stdin.as_mut().unwrap(), input.as_bytes()).ok();
        drop(child.stdin.take());
        let started = Instant::now();
        let o = child.wait_with_output().expect("hook output");
        assert!(started.elapsed() < Duration::from_secs(5) && o.status.success(), "the hook must end quickly with 0: {:?}", o.status);
        total = (total.0 + o.stdout.len(), total.1 + o.stderr.len());
    }
    total
}
