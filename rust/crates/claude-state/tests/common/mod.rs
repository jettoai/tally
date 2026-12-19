#![allow(dead_code)]
use claude_state::*;

pub fn stamp(pid: u32, conv: Option<&str>) -> Stamp {
    Stamp { child_pid: pid, proc_start: Some("start-1".into()), conversation_id: conv.map(str::to_string) }
}

pub fn identity(pid: u32, conv: Option<&str>) -> Identity {
    Identity { stamp: stamp(pid, conv), config_home: "/home/.claude8".into() }
}

pub fn registry(pid: u32, status: &str, waiting_for: Option<&str>, changed_at: f64) -> Registry {
    Registry {
        pid,
        status: status.into(),
        status_updated_at: Some(changed_at),
        waiting_for: waiting_for.map(str::to_string),
        version: Some("2.1.337".into()),
        observed_at: 0.0,
    }
}

pub fn notice(kind: &str, at: f64, stamp: Stamp) -> Notice {
    Notice { kind: kind.into(), at, stamp }
}

/// now = 0, pid 100, conversation "conv-a", registry read just now.
pub fn base(registry: Option<Registry>, notice: Option<Notice>) -> Inputs {
    Inputs { identity: identity(100, Some("conv-a")), now: 0.0, registry, notice, logins: vec![], background: None, open_question: None }
}

pub fn login(kind: LoginKind, at: f64, account: &str, stamp: Stamp) -> LoginEvent {
    LoginEvent { kind, at, account: account.into(), stamp }
}
