//! Offline replay of real windows through the judges, printing what `backgroundTasks` would say.
//! Ignored by default: it reads COPIES of real files from `TALLY_REPLAY_DIR` (`claude/<conversation>.jsonl`,
//! `claude/<conversation>/subagents/agent-<id>.jsonl`, `codex/rollout-*.jsonl`) and never the originals.
//! Run: `TALLY_REPLAY_DIR=<dir> cargo test -p tally_ffi replay -- --ignored --nocapture`.
use crate::uniffi_claudestate::{ClaudeWindow, FfiRegistry, FfiWindowInput};
use crate::uniffi_claudestate_tasks::FfiAuthoredLine;
use claude_state as cs;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

fn files(dir: &Path, ext: &str) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|e| e == ext)).collect();
    v.sort();
    v
}

fn ts(line: &str) -> Option<f64> {
    serde_json::from_str::<Value>(line).ok()?["timestamp"].as_str().and_then(cs::parse_timestamp)
}

/// Started and ended task ids read off the raw lines by substring and tag, independent of the roster.
fn oracle(lines: &[String]) -> (BTreeMap<String, String>, BTreeSet<String>) {
    let (mut started, mut ended) = (BTreeMap::new(), BTreeSet::new());
    for l in lines {
        let Ok(v) = serde_json::from_str::<Value>(l) else { continue };
        let r = &v["toolUseResult"];
        let id = r["backgroundTaskId"].as_str().or_else(|| r["taskId"].as_str().filter(|_| r["persistent"].is_boolean())).or_else(|| r["agentId"].as_str().filter(|_| r["status"] == "async_launched"));
        if let Some(id) = id {
            started.insert(id.to_string(), v["uuid"].as_str().unwrap_or_default().to_string());
        }
        if v["type"] == "queue-operation" {
            let c = v["content"].as_str().unwrap_or_default();
            let done = ["completed", "failed", "killed", "stopped"].iter().any(|s| c.contains(&format!("<status>{s}</status>")));
            if done && !c.contains("is waiting on its own background work") {
                for part in c.split("<task-id>").skip(1) {
                    ended.insert(part.split("</task-id>").next().unwrap_or_default().to_string());
                }
            }
        }
    }
    (started, ended)
}

/// The prompt a record belongs to by its own `promptId`: the uuid of the first plain user record carrying that id.
fn prompt_of(lines: &[String]) -> BTreeMap<String, String> {
    let mut m = BTreeMap::new();
    for l in lines {
        let Ok(v) = serde_json::from_str::<Value>(l) else { continue };
        if v["type"] == "user" && v["toolUseResult"].is_null() && v["isMeta"] != true && v["isSidechain"] != true {
            if let (Some(p), Some(u)) = (v["promptId"].as_str(), v["uuid"].as_str()) {
                m.entry(p.to_string()).or_insert_with(|| u.to_string());
            }
        }
    }
    m
}

fn input(conversation: &str, file: &Path, now: f64, transcript: Vec<String>, sub: Vec<FfiAuthoredLine>, turn: Vec<String>) -> FfiWindowInput {
    FfiWindowInput {
        child_pid: 7,
        proc_start: Some("1000000000000000".into()),
        conversation_id: Some(conversation.into()),
        config_home: "/h".into(),
        now,
        registry: Some(FfiRegistry { pid: 7, status: "idle".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
        notice: None,
        login_first_failed_at: None,
        login_last_failed_at: None,
        open_question_since: None,
        hook_lines: vec![],
        transcript_lines: transcript,
        subagent_lines: sub,
        turn_lines: turn,
        transcript_report: None,
        transcript_file: Some(file.to_string_lossy().into()),
    }
}

#[test]
#[ignore]
fn replay_claude_windows() {
    let Ok(root) = std::env::var("TALLY_REPLAY_DIR") else { return };
    for main in files(&Path::new(&root).join("claude"), "jsonl") {
        let conv = main.file_stem().unwrap().to_string_lossy().to_string();
        let lines: Vec<String> = std::fs::read_to_string(&main).unwrap().lines().map(String::from).collect();
        let mut subs: Vec<(f64, FfiAuthoredLine)> = vec![];
        for f in files(&main.with_extension("").join("subagents"), "jsonl") {
            let agent = f.file_stem().unwrap().to_string_lossy().trim_start_matches("agent-").to_string();
            for l in std::fs::read_to_string(&f).unwrap().lines() {
                subs.push((ts(l).unwrap_or(0.0), FfiAuthoredLine { agent_id: agent.clone(), line: l.into() }));
            }
        }
        subs.sort_by(|a, b| a.0.total_cmp(&b.0));
        let window = ClaudeWindow::default();
        let (mut fed, mut last_now) = (0, 0.0);
        for chunk in lines.chunks(300) {
            last_now = chunk.iter().rev().find_map(|l| ts(l)).unwrap_or(last_now);
            let take = subs.iter().skip(fed).take_while(|(t, _)| *t <= last_now).count();
            let sub: Vec<FfiAuthoredLine> = subs[fed..fed + take].iter().map(|(_, s)| FfiAuthoredLine { agent_id: s.agent_id.clone(), line: s.line.clone() }).collect();
            fed += take;
            let keep = |l: &&String| ["backgroundTaskId", "\"taskId\"", "async_launched", "queue-operation"].iter().any(|w| l.contains(w));
            window.observe(input(&conv, &main, last_now, chunk.iter().filter(keep).cloned().collect(), sub, chunk.to_vec()));
        }
        let snap = window.inner.lock().unwrap().last.clone().unwrap().0;
        let (started, ended) = oracle(&lines);
        let sub_lines: Vec<String> = subs.iter().map(|(_, s)| s.line.clone()).collect();
        let (sub_started, _) = oracle(&sub_lines);
        let prompts = prompt_of(&lines);
        println!("== claude window {conv}: {} main lines, {} subagent lines", lines.len(), sub_lines.len());
        println!("   file says: started {} in main + {} inside subagents; {} ended ids", started.len(), sub_started.len(), ended.len());
        let expected: BTreeSet<&String> = started.keys().chain(sub_started.keys()).filter(|id| !ended.contains(*id)).collect();
        let got: BTreeSet<&String> = snap.background_tasks.iter().map(|t| &t.key.id).collect();
        println!("   alive by the file's own starts and ends: {}; roster lists: {}; same set: {}", expected.len(), got.len(), expected == got);
        println!("   only in the file's arithmetic: {:?}; only in the roster: {:?}", expected.difference(&got).collect::<Vec<_>>(), got.difference(&expected).collect::<Vec<_>>());
        let (mut origin_ok, mut origin_none, mut origin_bad, mut with_parent) = (0, 0, 0, 0);
        for t in &snap.background_tasks {
            with_parent += usize::from(t.parent.is_some());
            // Started in the main transcript: that line's own promptId. Started inside a subagent: the
            // turn the subagent itself was started in.
            let launch_of = |id: &str| lines.iter().find(|l| l.contains(&format!("\"{id}\"")) && l.contains("toolUseResult") && !l.contains("\"isSidechain\":true"));
            let launch = launch_of(t.parent.as_ref().map_or(&t.key.id, |p| &p.id));
            let want = launch.and_then(|l| serde_json::from_str::<Value>(l).ok()).and_then(|v| v["promptId"].as_str().and_then(|p| prompts.get(p).cloned()));
            match (&t.origin_turn, want) {
                (Some(a), Some(b)) if *a == b => origin_ok += 1,
                (None, _) => origin_none += 1,
                _ => origin_bad += 1,
            }
            println!("   - {:?} {} started {} origin {:?} parent {:?}", t.class, t.key.id, tally_session_send::tasks::iso8601(t.started_at), t.origin_turn.as_deref().map(|s| &s[..8]), t.parent.as_ref().map(|p| &p.id));
        }
        println!("   origin_turn: {origin_ok} agree with the file's promptId, {origin_none} none, {origin_bad} disagree; {with_parent} with a parent subagent");
        println!("   background_count {:?}, rows published: {:?}", snap.background_count, crate::uniffi_claudestate_tasks::rows_of(&snap).map(|r| r.len()));
    }
}

#[test]
#[ignore]
fn replay_codex_windows() {
    use cs::codex::{ChildStamp, Observation, Window};
    let Ok(root) = std::env::var("TALLY_REPLAY_DIR") else { return };
    for f in files(&Path::new(&root).join("codex"), "jsonl") {
        let text = std::fs::read_to_string(&f).unwrap();
        let child = ChildStamp { pid: 7, start: Some("1".into()) };
        let obs = Observation { child: child.clone(), fresh_launch: false, rollout_caught_up: true, permission_hook_pending: false };
        let mut w = Window::new(0.0);
        let (mut started, mut completed, mut spawns) = (BTreeSet::new(), BTreeSet::new(), 0);
        println!("== codex rollout {}", f.file_name().unwrap().to_string_lossy());
        let mut after_activity = false;
        for l in text.split_inclusive('\n') {
            w.feed_rollout(&child, l.as_bytes());
            // The spawn's answer comes a few milliseconds after the `started` record: look again then.
            if std::mem::take(&mut after_activity) {
                let verdict = w.observe(&obs);
                println!("   next line      : background {:?} count {:?} card {:?}", verdict.background, verdict.background_count, verdict.card);
            }
            if l.contains("\"SubAgentActivity\"") {
                after_activity = true;
                let v: Value = serde_json::from_str(l).unwrap();
                let (kind, id) = (v["payload"]["item"]["kind"].as_str().unwrap_or("?").to_string(), v["payload"]["item"]["agent_thread_id"].as_str().unwrap_or("?").to_string());
                match kind.as_str() {
                    "started" => drop(started.insert(id.clone())),
                    "completed" => drop(completed.insert(id.clone())),
                    _ => {}
                }
                let verdict = w.observe(&obs);
                println!("   after {kind:>10} {}: background {:?} count {:?} card {:?}", &id[..8.min(id.len())], verdict.background, verdict.background_count, verdict.card);
            }
            spawns += usize::from(l.contains("\"name\":\"spawn_agent\"") && l.contains("\"function_call\""));
        }
        let verdict = w.observe(&obs);
        println!("   file says: {} spawn calls, {} started, {} completed; end of file: background {:?} count {:?} card {:?} reason_code {}", spawns, started.len(), completed.len(), verdict.background, verdict.background_count, verdict.card, verdict.reason_code);
    }
}
