//! UniFFI surface of `session-send::listing`: `tally session list` rendered whole in Rust; Swift passes
//! the roster rows in and prints the string that comes back.
use crate::uniffi_agent_census::{FfiAgent, FfiCensus};
use crate::uniffi_sessionsend::{rows as candidate_rows, FfiSendCandidate};
use tally_session_send as ss;

#[derive(uniffi::Record)]
pub struct FfiListRow {
    pub candidate: FfiSendCandidate,
    pub worktree: Option<String>,
    pub send_capabilities: Vec<String>,
    pub refusal: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiListFormat {
    Text,
    Json,
    Hook,
}

/// The roster rows as `session-send` takes them (shared with `uniffi_sessionmachine`).
pub(crate) fn list_rows(rows: Vec<FfiListRow>) -> Vec<ss::listing::ListRow> {
    let (cands, extra): (Vec<_>, Vec<_>) =
        rows.into_iter().map(|r| (r.candidate, (r.worktree, r.send_capabilities, r.refusal))).unzip();
    candidate_rows(cands)
        .into_iter()
        .zip(extra)
        .map(|(candidate, (worktree, send_capabilities, refusal))| ss::listing::ListRow {
            candidate,
            worktree,
            send_capabilities,
            refusal,
        })
        .collect()
}

/// The list in one format; `self_supervisor_pid` is the caller's own window (TALLY_SUPERVISOR_PID),
/// `state_dir` where the sidecars live (the resolver reads them to decide what can be sent to).
/// `census` is the `--all` sweep: None means it was not taken (no `external` key); Hook ignores it.
#[uniffi::export]
pub fn session_list_render(
    rows: Vec<FfiListRow>,
    self_supervisor_pid: Option<u32>,
    state_dir: String,
    format: FfiListFormat,
    census: Option<FfiCensus>,
) -> String {
    let list = list_rows(rows);
    let dir = std::path::Path::new(&state_dir);
    // Only `agents`: `internal` is Tally's own usage probes, which are not the user's coding agents.
    let external: Option<Vec<ss::listing::External>> = census.map(|c| c.agents.into_iter().map(external).collect());
    match format {
        FfiListFormat::Text => ss::listing::render_text(&list, self_supervisor_pid, dir, external.as_deref()),
        FfiListFormat::Json => ss::listing::render_json(&list, self_supervisor_pid, dir, external.as_deref()),
        FfiListFormat::Hook => ss::listing::render_hook(&list, self_supervisor_pid, dir),
    }
}

fn external(a: FfiAgent) -> ss::listing::External {
    ss::listing::External {
        pid: a.pid,
        provider: a.provider,
        kind: a.kind,
        launcher: a.launcher,
        parent: a.parent,
        directory: a.directory,
        state: a.state,
        state_source: a.state_source,
        rule_id: a.rule_id,
        rule_version: a.rule_version,
        process_start: tally_agent_census::registry::format_iso_utc(a.process_start_us),
        terminal: a.terminal,
        terminal_host: a.terminal_host,
        send_refusal: a.send_refusal,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn agent(pid: u32, kind: &str) -> FfiAgent {
        FfiAgent {
            pid,
            process_start_us: 1_796_732_837_816_000,
            provider: "claude".into(),
            kind: kind.into(),
            launcher: "external".into(),
            launcher_evidence: "no_supervisor".into(),
            parent: None,
            address: None,
            directory: Some("/Users/u/.claude".into()),
            cwd_mismatch: false,
            terminal: Some("/dev/ttys007".into()),
            terminal_host: "unknown".into(),
            state: "idle".into(),
            state_source: "claude_native".into(),
            detail_code: None,
            stale: false,
            background: false,
            rule_id: None,
            rule_version: None,
            send_capabilities: vec![],
            send_refusal: Some("not_tally_held".into()),
        }
    }

    fn census() -> FfiCensus {
        FfiCensus { agents: vec![agent(46278, "interactive")], internal: vec![agent(99999, "headless")] }
    }

    fn render(format: FfiListFormat, c: Option<FfiCensus>) -> String {
        session_list_render(vec![], None, "/nonexistent-tally-state".into(), format, c)
    }

    #[test]
    fn the_census_agents_become_external_rows_with_an_iso_start_and_the_probes_stay_out() {
        let v: serde_json::Value = serde_json::from_str(&render(FfiListFormat::Json, Some(census()))).unwrap();
        let ext = v["external"].as_array().unwrap();
        assert_eq!(ext.len(), 1);
        assert_eq!((ext[0]["pid"].as_u64(), ext[0]["processStart"].as_str()), (Some(46278), Some("2026-12-08T12:27:17Z")));
        assert!(!render(FfiListFormat::Json, Some(census())).contains("99999"));
    }

    #[test]
    fn a_screen_state_names_its_rule_and_manifest_and_other_rows_name_neither() {
        let mut gemini = agent(77, "interactive");
        (gemini.provider, gemini.state, gemini.state_source) = ("gemini".into(), "blocked".into(), "screen_manifest".into());
        (gemini.rule_id, gemini.rule_version) = (Some("apply_or_allow_change".into()), Some("2026.06.10.1".into()));
        let c = FfiCensus { agents: vec![gemini, agent(46278, "interactive")], internal: vec![] };
        let v: serde_json::Value = serde_json::from_str(&render(FfiListFormat::Json, Some(c))).unwrap();
        let by_pid = |pid: u64| v["external"].as_array().unwrap().iter().find(|e| e["pid"] == pid).unwrap().clone();
        let g = by_pid(77);
        assert_eq!((g["state"].as_str(), g["stateSource"].as_str(), g["ruleId"].as_str(), g["ruleVersion"].as_str()), (Some("blocked"), Some("screen_manifest"), Some("apply_or_allow_change"), Some("2026.06.10.1")));
        let other = by_pid(46278);
        assert!(other.get("ruleId").is_none() && other.get("ruleVersion").is_none());
    }

    #[test]
    fn no_census_means_no_external_key_and_the_hook_ignores_one() {
        assert!(serde_json::from_str::<serde_json::Value>(&render(FfiListFormat::Json, None)).unwrap().get("external").is_none());
        assert_eq!(render(FfiListFormat::Hook, Some(census())), render(FfiListFormat::Hook, None));
    }
}
